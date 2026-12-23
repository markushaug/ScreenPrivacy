cask "screenprivacy" do
  version "1.2.0"
  sha256 :no_check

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
