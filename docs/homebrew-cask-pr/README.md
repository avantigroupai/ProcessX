# Submitting ProcessX to `homebrew/homebrew-cask`

This directory holds the ready-to-submit core Homebrew Cask template (`processx.rb`) for upstream `Homebrew/homebrew-cask` (`Casks/p/processx.rb`).

Until upstream notability thresholds are met, users install via the official Avanti Group AI tap:

```sh
brew install --cask avantigroupai/tap/processx
```

## Upstream `homebrew/homebrew-cask` Notability & PR Checklist

Before opening a PR against `Homebrew/homebrew-cask`:

1. **GitHub Notability Thresholds** (Homebrew Cask `notability` check):
   - [ ] Repository has **>= 75 GitHub stars** (or >= 30 forks / >= 30 watchers / notable independent coverage).
   - [ ] Repository is non-trivial, actively maintained, and has tagged GitHub Releases with a signed/notarized universal `.dmg` (`ProcessX-<version>-universal.dmg`).
2. **Artifact & Checksum Parity:**
   - [ ] `version` and `sha256` match `SHA256SUMS.txt` on the latest GitHub Release.
   - [ ] `url` uses `verified: "github.com/avantigroupai/ProcessX/"` because `homepage` is `https://avantigroupai.github.io/processx-web/`.
   - [ ] App is Developer ID signed and Apple notarized (`spctl -a -vv /Applications/ProcessX.app`).
3. **Homebrew Lint & Audit Gates:**
   - [ ] `brew style --fix Casks/p/processx.rb` passes with `0` offenses.
   - [ ] `brew audit --cask --online --new Casks/p/processx.rb` passes with `0` errors.
   - [ ] `brew install --cask Casks/p/processx.rb` and `brew uninstall --zap --cask processx` verified cleanly on macOS.
4. **Submission:**
   - [ ] Fork `Homebrew/homebrew-cask`, copy `docs/homebrew-cask-pr/processx.rb` to `Casks/p/processx.rb`, and open PR with title `processx 1.2.6 (new cask)`.
