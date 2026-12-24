cask "screenprivacy" do
  version "1.2.1"
  sha256 "4f382c81f83a9bd6bcda0441bb3836a0d9b15026353d0af8a094280082744831"

  url "https://github.com/markushaug/ScreenPrivacy/releases/download/v#{version}/ScreenPrivacy-v#{version}.dmg"
  name "ScreenPrivacy"
  desc "Real-time on-device screen & browser redaction for macOS"
  homepage "https://github.com/markushaug/ScreenPrivacy"

  depends_on macos: ">= :sonoma"

  app "ScreenPrivacy.app"

  zap trash: [
    "~/Library/Preferences/com.markus.screenprivacy.plist",
  ]
end
