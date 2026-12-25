require "digest/sha256"

assets_dir = ARGV[0]? || "assets"
digest = Digest::SHA256.new

Dir.glob("#{assets_dir}/**/*").select { |file| File.file?(file) }.sort!.each do |file|
  digest.update(file.lchop("#{assets_dir}/"))
  digest.update("\0")
  digest.update(Digest::SHA256.hexdigest(File.read(file)))
  digest.update("\n")
end

# Emit a Crystal string literal for use by the build-time macro.
print digest.final.hexstring[0, 12].inspect
