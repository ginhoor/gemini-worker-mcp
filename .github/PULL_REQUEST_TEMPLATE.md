## Summary

- What changed and why?

## Verification

- [ ] `sh -n scripts/build.sh scripts/install-app.sh scripts/package-release.sh`
- [ ] `swift test -Xswiftc -warnings-as-errors`
- [ ] `bash scripts/build.sh --check-only --universal`
- [ ] `node --test adapters/dsh/test_dsh_project.mjs`
- [ ] `python3 -B -m unittest discover -s tests -p 'test_worker.py' -v`
- [ ] Confirmed no personal paths, secrets, `.sqlite` files, or private conversation logs are included.
