require "./spec_helper"
require "../src/celerite"
require "../src/celerite/compact_index/cache"

def yanked_parser_with(versions : String) : Celerite::CompactIndex::Parser
  cache = Celerite::CompactIndex::Cache.new(File.tempname("celerite-ci", "cache"), nil)
  File.write(File.join(cache.directory, "versions"), versions)
  Celerite::CompactIndex::Parser.new(cache)
end

module Celerite
  describe CompactIndex::Parser do
    # The reference (`bundler/compact_index_client/parser.rb`) keys yanks on
    # `[name, version, platform]` only, so `- 1.0.0` removes the listed entry
    # even though the yank line itself carries no info checksum.
    it "removes a version that a later yank line names" do
      versions = yanked_parser_with("---\ndemo 1.0.0,1.1.0 abc\ndemo -1.0.0\n").versions
      versions["demo"].map(&.version).should eq(["1.1.0"])
    end

    it "treats a repeated yank as a no-op" do
      versions = yanked_parser_with("---\ndemo 1.0.0,1.1.0 abc\ndemo -1.0.0\ndemo -1.0.0\n").versions
      versions["demo"].map(&.version).should eq(["1.1.0"])
      versions["demo"].map(&.yanked).should eq([false])
    end

    it "ignores a yank for a version that was never listed" do
      versions = yanked_parser_with("---\ndemo 1.0.0 abc\ndemo -9.9.9\n").versions
      versions["demo"].map(&.version).should eq(["1.0.0"])
    end

    it "removes only the platform named by the yank line" do
      versions = yanked_parser_with("---\ndemo 1.0.0,1.0.0-x86_64-linux abc\ndemo -1.0.0-x86_64-linux\n").versions
      versions["demo"].map { |v| "#{v.version}-#{v.platform}" }.should eq(["1.0.0-ruby"])
    end
  end
end
