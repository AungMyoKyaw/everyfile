cask "everyfile" do
  version "1.0.0"
  sha256 :no_check # Replace with SHA-256 of EveryFile-#{version}-universal.dmg upon GitHub Release

  url "https://github.com/AungMyoKyaw/everyfile/releases/download/v#{version}/EveryFile-#{version}-universal.dmg"
  name "EveryFile"
  desc "Instant native file search engine inspired by Voidtools Everything"
  homepage "https://github.com/AungMyoKyaw/everyfile"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on macos: :sequoia

  app "EveryFile.app"
  binary "#{appdir}/EveryFile.app/Contents/Helpers/ef"

  zap trash: [
    "~/Library/Containers/com.aungmyokyaw.everyfile",
    "~/Library/Application Support/EveryFile",
    "~/Library/Caches/com.aungmyokyaw.everyfile",
    "~/Library/Preferences/com.aungmyokyaw.everyfile.plist",
    "~/Library/Saved Application State/com.aungmyokyaw.everyfile.savedState",
  ]
end
