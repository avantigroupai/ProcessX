cask "processx" do
  version "1.2.6"
  sha256 "93aa6e0daca515a8e599e35c58fa87e349cc0ff95c6a806f31cd205ee3260cc0"

  url "https://github.com/avantigroupai/ProcessX/releases/download/v#{version}/ProcessX-#{version}-universal.dmg"
  name "ProcessX"
  desc "Reversible PRIO_DARWIN_BG throttling, Swap-vs-SSD diagnostics, and cleanup"
  homepage "https://avantigroupai.github.io/processx-web/"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on macos: :tahoe

  app "ProcessX.app"

  zap trash: [
    "~/Library/Application Support/ProcessX",
    "~/Library/Caches/dev.honato.processx",
    "~/Library/Preferences/dev.honato.processx.plist",
  ]
end
