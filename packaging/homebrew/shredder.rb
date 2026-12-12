# Homebrew formula template for a personal tap (github.com/<you>/homebrew-tap).
# It builds the command-line tool from source, so there is no Gatekeeper
# warning. Update the release tag and its sha256 for each new release.
class Shredder < Formula
  desc "Delete files so they can't be recovered, and say honestly how sure that is"
  homepage "https://github.com/neerajmg/shredder"
  url "https://github.com/neerajmg/shredder/archive/refs/tags/v0.1.0.tar.gz"
  sha256 "REPLACE_WITH_SHA256_OF_THE_TARBALL"
  license "MIT"

  depends_on xcode: ["15.0", :build]
  depends_on :macos

  def install
    system "swift", "build", "-c", "release", "--disable-sandbox", "--product", "shredder"
    bin.install ".build/release/shredder"
  end

  test do
    assert_match version.to_s, shell_output("#{bin}/shredder version")
    (testpath/"victim.txt").write "secret"
    system bin/"shredder", "shred", "--yes", "--hide-names", testpath/"victim.txt"
    refute_predicate testpath/"victim.txt", :exist?
  end
end
