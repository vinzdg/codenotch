cask "codenotch" do
  version "1.29.0"
  sha256 "9a1baf0357e45712f150610f96614129f3647277f89b906636170e19684a9aa7"

  url "https://github.com/vinzdg/codenotch/releases/download/v#{version}/Codenotch.dmg"
  name "Codenotch"
  desc "Screen-edge notch for coding assistant usage limits and session status"
  homepage "https://github.com/vinzdg/codenotch"

  livecheck do
    url :url
    strategy :github_latest
  end

  auto_updates true
  depends_on macos: :sequoia

  app "Codenotch.app"

  uninstall quit: "com.vinz.codenotch"

  zap trash: [
    "~/Library/Application Support/Codenotch",
    "~/Library/Caches/Codenotch",
    "~/Library/Caches/com.vinz.codenotch",
    "~/Library/HTTPStorages/com.vinz.codenotch",
    "~/Library/HTTPStorages/com.vinz.codenotch.binarycookies",
    "~/Library/Preferences/com.vinz.codenotch.plist",
    "~/Library/Saved Application State/com.vinz.codenotch.savedState",
    "~/Library/WebKit/com.vinz.codenotch",
  ]
end
