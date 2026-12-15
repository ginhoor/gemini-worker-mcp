# Template Homebrew Cask for publishing in a tap (e.g. homebrew-tap/Casks/gemini-worker.rb).
# Update `version` and `sha256` from SHA256SUMS.txt on each GitHub Release.
cask "gemini-worker" do
  version "3.2.1"
  sha256 :no_check # Replace with SHA-256 from Gemini-Worker-v#{version}-macos.zip / SHA256SUMS.txt

  url "https://github.com/ginhoor/gemini-worker-mcp/releases/download/v#{version}/Gemini-Worker-v#{version}-macos.zip"
  name "Gemini Worker"
  desc "Native macOS menu-bar concurrent scheduler, CLI, and stdio MCP server for Gemini.app"
  homepage "https://github.com/ginhoor/gemini-worker-mcp"

  depends_on macos: ">= :sonoma"

  app "Gemini Worker.app"
  binary "#{appdir}/Gemini Worker.app/Contents/MacOS/GeminiWorker", target: "gemini-worker"

  postflight do
    # Release builds are ad-hoc signed without Apple notarization.
    system_command "/usr/bin/xattr",
                   args: ["-dr", "com.apple.quarantine", "#{appdir}/Gemini Worker.app"],
                   sudo: false
  end

  zap trash: [
    "~/Library/Application Support/Gemini Worker",
    "~/Library/Logs/Gemini Worker",
  ]
end
