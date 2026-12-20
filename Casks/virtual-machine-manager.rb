cask "virtual-machine-manager" do
  arch arm: "arm64", intel: "x86_64"

  version "0.1.0"
  sha256 arm:   "9b134a21a8187a22a4f3bdfad1d7ead8e36faaeac6979a81fc6c21b86a985147",
         intel: "10a864d8bc6dbf1ecf5e50f5c44129ff72cb97006482c9dd891eada0ee54401c"

  url "https://github.com/swimming-bookstore/virtual-machine-manager/releases/download/v#{version}/Virtual-Machine-Manager-#{version}-#{arch}.dmg"
  name "Virtual Machine Manager"
  desc "Instant Debian 13 desktop VMs on Virtualization.framework with MCP control"
  homepage "https://vmm.whs.hk"

  depends_on macos: ">= :sonoma"

  app "virtual-machine-manager.app"
  binary "#{appdir}/virtual-machine-manager.app/Contents/MacOS/virtual-machine-worker"

  zap trash: "~/Library/Application Support/virtual-machine-manager"
end
