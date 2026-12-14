cask "virtual-machine-manager" do
  arch arm: "arm64", intel: "x86_64"

  version "0.1.0"
  sha256 arm:   "REPLACE_WITH_ARM64_DMG_SHA256",
         intel: "REPLACE_WITH_X86_64_DMG_SHA256"

  url "https://github.com/swimming-bookstore/virtual-machine-manager/releases/download/v#{version}/Virtual-Machine-Manager-#{version}-#{arch}.dmg"
  name "Virtual Machine Manager"
  desc "Instant Debian 13 desktop VMs on Virtualization.framework with MCP control"
  homepage "https://github.com/swimming-bookstore/virtual-machine-manager"

  depends_on macos: ">= :sonoma"

  app "virtual-machine-manager.app"
  binary "#{appdir}/virtual-machine-manager.app/Contents/MacOS/virtual-machine-worker"

  zap trash: "~/Library/Application Support/virtual-machine-manager"
end
