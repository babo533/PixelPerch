cask "pixel-perch" do
  version "0.2.0"
  sha256 :no_check # Replace with SHA-256 from PixelPerch-<version>-macos-arm64.sha256 on release

  url "https://github.com/sarafujimoto/PixelPerch/releases/download/v#{version}/PixelPerch-#{version}-macos-arm64.dmg"
  name "Pixel Perch"
  desc "Quiet, local-first macOS companion and workflow guardrails for AI coding agents"
  homepage "https://github.com/sarafujimoto/PixelPerch"

  depends_on macos: ">= :sonoma"

  app "PixelPerch.app"
  binary "#{appdir}/PixelPerch.app/Contents/MacOS/perch"
  binary "#{appdir}/PixelPerch.app/Contents/MacOS/perch-discover"

  uninstall quit:   "dev.pixelperch.app",
            script: {
              executable:   "#{appdir}/PixelPerch.app/Contents/MacOS/perch",
              args:         ["disconnect"],
              must_succeed: false,
            }

  zap trash: [
    "~/Library/Application Support/PixelPerch",
    "~/Library/Preferences/dev.pixelperch.app.plist",
  ]
end
