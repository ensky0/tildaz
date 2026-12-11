# Homebrew cask 틀 (#921). dist/macos/homebrew/update.sh 가 @VERSION@ · @SHA256@ 를 채워
# ensky0/homebrew-tildaz 의 Casks/tildaz.rb 로 올린다. 번들 ID · 경로가 바뀌면 여기를 고친다.
# 위 두 줄 주석은 update.sh 가 지우고 올린다.
cask "tildaz" do
  version "@VERSION@"
  sha256 "@SHA256@"

  url "https://github.com/ensky0/tildaz/releases/download/v#{version}/tildaz-v#{version}-macos.dmg"
  name "TildaZ"
  desc "Quake-style drop-down terminal built on libghostty-vt"
  homepage "https://tildaz.dev/"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on macos: :sequoia

  app "TildaZ.app"

  # me.ensky0.tildaz is the app ID before v0.11.0 (#903).
  uninstall launchctl: ["dev.tildaz", "me.ensky0.tildaz"],
            quit:      "dev.tildaz"

  zap trash: [
    "~/.config/tildaz",
    "~/Library/Caches/tildaz",
    "~/Library/LaunchAgents/dev.tildaz.plist",
    "~/Library/LaunchAgents/me.ensky0.tildaz.plist",
    "~/Library/Logs/tildaz",
  ]

  caveats <<~EOS
    TildaZ is signed with a self-signed certificate and is not notarized.
    If macOS blocks the first launch, run:
      xattr -d com.apple.quarantine #{appdir}/TildaZ.app

    Then grant Input Monitoring and Device Control and Data Access
    (Accessibility before macOS 27) in System Settings > Privacy & Security.
  EOS
end
