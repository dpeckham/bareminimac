# Homebrew formula. This repository doubles as its own tap:
#   brew tap dpeckham/bareminimac https://github.com/dpeckham/bareminimac
#   brew install bareminimac
#
# Builds from source because the app is not notarized; a locally built app is not quarantined,
# so Gatekeeper does not need to be bypassed.
class Bareminimac < Formula
  desc "Menu bar app that stops everything not part of macOS to free memory, CPU and network"
  homepage "https://github.com/dpeckham/bareminimac"
  url "https://github.com/dpeckham/bareminimac/archive/refs/tags/v1.0.0.tar.gz"
  sha256 "0000000000000000000000000000000000000000000000000000000000000000"
  head "https://github.com/dpeckham/bareminimac.git", branch: "main"

  depends_on xcode: ["16.0", :build]
  depends_on macos: :sonoma

  def install
    system "scripts/build-app.sh", "release", *std_swift_args
    prefix.install "build/Bare Minimac.app"
    bin.install_symlink prefix/"Bare Minimac.app/Contents/Helpers/bareminimac"
  end

  def caveats
    <<~EOS
      Bare Minimac.app is in:
        #{opt_prefix}/Bare Minimac.app

      Start it with:
        open "#{opt_prefix}/Bare Minimac.app"

      To list it in /Applications (and Spotlight, Launchpad):
        ln -sf "#{opt_prefix}/Bare Minimac.app" /Applications/
    EOS
  end

  test do
    assert_equal version.to_s, shell_output("#{bin}/bareminimac --version").strip
    plist = prefix/"Bare Minimac.app/Contents/Info.plist"
    assert_equal version.to_s,
                 shell_output("/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' '#{plist}'").strip
  end
end
