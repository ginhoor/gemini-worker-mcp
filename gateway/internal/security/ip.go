package security

import (
	"net"
	"net/http"
	"net/netip"
	"strings"
)

// NormalizeIP trims whitespace, strips IPv6 brackets, and unwraps IPv4-mapped IPv6 addresses.
func NormalizeIP(raw string) string {
	s := strings.TrimSpace(raw)
	if strings.HasPrefix(s, "[") && strings.HasSuffix(s, "]") {
		s = strings.TrimSpace(s[1 : len(s)-1])
	}
	addr, err := netip.ParseAddr(s)
	if err != nil {
		return s
	}
	if addr.Zone() != "" {
		return s
	}
	return addr.Unmap().String()
}

// ParseIP parses a bare IP address (no zone) and unwraps IPv4-mapped IPv6.
func ParseIP(raw string) (netip.Addr, bool) {
	s := strings.TrimSpace(raw)
	if strings.HasPrefix(s, "[") && strings.HasSuffix(s, "]") {
		s = strings.TrimSpace(s[1 : len(s)-1])
	}
	addr, err := netip.ParseAddr(s)
	if err != nil || addr.Zone() != "" {
		return netip.Addr{}, false
	}
	return addr.Unmap(), true
}

// IsLoopbackIP strictly allows only 127.0.0.1 or ::1 (after unwrapping ::ffff:127.0.0.1).
func IsLoopbackIP(raw string) bool {
	addr, ok := ParseIP(raw)
	if !ok {
		return false
	}
	s := addr.String()
	return s == "127.0.0.1" || s == "::1"
}

// ValidateCIDR validates an explicit IPv4 or IPv6 CIDR string (e.g., 127.0.0.1/32, 100.64.0.0/10).
func ValidateCIDR(raw string) bool {
	s := strings.TrimSpace(raw)
	if !strings.Contains(s, "/") {
		return false
	}
	p, err := netip.ParsePrefix(s)
	if err != nil || p.Addr().Zone() != "" {
		return false
	}
	return true
}

// IPMatchesCIDR checks whether ip belongs to cidr with strict address-family matching.
func IPMatchesCIDR(ipStr, cidrStr string) bool {
	addr, ok := ParseIP(ipStr)
	if !ok {
		return false
	}
	prefix, err := netip.ParsePrefix(strings.TrimSpace(cidrStr))
	if err != nil || prefix.Addr().Zone() != "" {
		return false
	}
	// Normalize IPv4-mapped CIDR prefixes cleanly if any.
	pAddr := prefix.Addr()
	if pAddr.Is4In6() {
		unmapped := pAddr.Unmap()
		bits := prefix.Bits() - 96
		if bits < 0 || bits > 32 {
			return false
		}
		prefix = netip.PrefixFrom(unmapped, bits)
	}
	if addr.Is4() != prefix.Addr().Is4() {
		return false
	}
	return prefix.Contains(addr)
}

// ExtractPeerIP extracts and normalizes the IP from net/http Request.RemoteAddr.
func ExtractPeerIP(remoteAddr string) string {
	trimmed := strings.TrimSpace(remoteAddr)
	if host, _, err := net.SplitHostPort(trimmed); err == nil {
		return NormalizeIP(host)
	}
	return NormalizeIP(trimmed)
}

// InvalidProxyClientIP is a non-IP sentinel returned when --trust-proxy is active behind a loopback
// peer and the rightmost X-Forwarded-For token cannot be parsed as a valid IP, guaranteeing
// fail-closed rejection by CIDR allowlists rather than falling back to 127.0.0.1.
const InvalidProxyClientIP = "invalid-xff"

// ResolveClientIP returns the effective client IP.
//   - When trustProxy is false, all X-Forwarded-For / X-Real-IP headers are completely ignored.
//   - When trustProxy is true AND the TCP peer is loopback (127.0.0.1 or ::1), all X-Forwarded-For
//     header values are merged in order and the rightmost valid IP is returned (defeating left-side spoofing).
//   - If X-Forwarded-For is present under trustProxy behind a loopback peer but the rightmost token is
//     malformed, returns InvalidProxyClientIP so CIDR enforcement fails closed.
//   - X-Real-IP is always ignored.
func ResolveClientIP(remoteAddr string, xffHeaders []string, trustProxy bool) string {
	peerIP := ExtractPeerIP(remoteAddr)
	if !trustProxy || !IsLoopbackIP(peerIP) || len(xffHeaders) == 0 {
		return peerIP
	}

	var tokens []string
	for _, hdr := range xffHeaders {
		for _, part := range strings.Split(hdr, ",") {
			if clean := strings.TrimSpace(part); clean != "" {
				tokens = append(tokens, clean)
			}
		}
	}
	if len(tokens) == 0 {
		return peerIP
	}

	// Only inspect the rightmost token appended by the trusted loopback reverse proxy.
	// If the rightmost token is malformed, fail closed via InvalidProxyClientIP rather than
	// trusting client-controlled left tokens or inheriting loopback 127.0.0.1.
	rightmost := tokens[len(tokens)-1]
	if addr, ok := ParseIP(rightmost); ok {
		return addr.String()
	}
	// Handle optional host:port formatting if a proxy included port (e.g., [::1]:1234 or 100.64.0.5:443).
	if host, _, err := net.SplitHostPort(rightmost); err == nil {
		if addr, ok := ParseIP(host); ok {
			return addr.String()
		}
	}
	return InvalidProxyClientIP
}

var proxyForwardingHeaders = []string{
	"X-Forwarded-For",
	"Forwarded",
	"X-Real-IP",
	"X-Forwarded-Host",
	"X-Forwarded-Proto",
	"Via",
	"Tailscale-User-Login",
	"Tailscale-User-Name",
	"Tailscale-User-Profile-Pic",
	"Tailscale-Caps",
}

// HasProxyForwardingHeaders reports whether any reverse-proxy or Tailscale Serve forwarding header
// key is present on the request (even with an empty value, failing closed against proxy header stripping).
func HasProxyForwardingHeaders(h http.Header) bool {
	if h == nil {
		return false
	}
	for _, name := range proxyForwardingHeaders {
		if _, exists := h[http.CanonicalHeaderKey(name)]; exists {
			return true
		}
	}
	return false
}

// IsDirectLoopback returns true ONLY when the raw TCP peer is loopback (127.0.0.1 or ::1),
// the resolved client IP is loopback, AND zero proxy/Tailscale forwarding headers are present.
// This prevents remote callers behind Tailscale Serve (or any local reverse proxy) from bypassing
// loopback-only endpoints even when --trust-proxy is enabled or misconfigured.
func IsDirectLoopback(remoteAddr string, headers http.Header, resolvedClientIP string) bool {
	peerIP := ExtractPeerIP(remoteAddr)
	if !IsLoopbackIP(peerIP) {
		return false
	}
	if !IsLoopbackIP(resolvedClientIP) {
		return false
	}
	if HasProxyForwardingHeaders(headers) {
		return false
	}
	return true
}
