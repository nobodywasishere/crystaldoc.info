require "../spec_helper"

describe CrystalDoc::Builder do
  it "publishes a local shard when the service checkout is under /tmp" do
    root = File.join("/tmp", "crystaldoc-checkout-#{UUID.random}")
    Dir.mkdir(root, 0o700)
    begin
      source = File.join(root, "fixture")
      Dir.mkdir_p("#{source}/src")
      File.write("#{source}/shard.yml", "name: fixture\nversion: 0.1.0\n")
      File.write("#{source}/src/fixture.cr", "# A local fixture.\nmodule Fixture\nend\n")
      Process.run("git", ["init", "-q"], chdir: source).success?.should be_true
      Process.run("git", ["add", "."], chdir: source).success?.should be_true
      Process.run("git", ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.org",
                          "-c", "commit.gpgsign=false", "commit", "-qm", "fixture"], chdir: source).success?.should be_true
      repo = CrystalDoc::Repo.new(0, "local", "spec", "fixture", source)
      Dir.cd(root) do
        CrystalDoc::Builder.new(0).build_git(repo, "HEAD").should be_true
        File.read("public/local/spec/fixture/HEAD/index.html").should contain("crystaldoc-post-process")
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end

  context "returns true" do
    it "if doc generation succeeds" do
      builder = CrystalDoc::Builder.new(0)

      repo = CrystalDoc::Repo.new(0, "github", "crystal-lang", "shards", "https://github.com/crystal-lang/shards")

      builder.build_git(repo, "master").should be_true

      repo = CrystalDoc::Repo.new(0, "github", "Ragmaanir", "id3", "https://github.com/Ragmaanir/id3")

      builder.build_git(repo, "v0.1.1").should be_true
    end
  end

  context "returns false" do
    it "if repo url doesn't exist" do
      builder = CrystalDoc::Builder.new(1)

      repo = CrystalDoc::Repo.new(0, "this", "repo", "doesnt", "https://example.com/exist")

      builder.build_git(repo, "master").should be_false
    end

    it "if doc generation failed" do
      builder = CrystalDoc::Builder.new(2)

      repo = CrystalDoc::Repo.new(0, "github", "Ragmaanir", "id3", "https://github.com/Ragmaanir/id3")

      builder.build_git(repo, "0.1.0").should be_false
    end
  end

  pending "builds fossil docs" do
    ENV["USER"] = "cicd"

    builder = CrystalDoc::Builder.new(3)

    repo = CrystalDoc::Repo.new(0, "chiselapp", "MistressRemilia", "libremiliacr", "https://chiselapp.com/user/MistressRemilia/repository/libremiliacr/index")

    builder.build_fossil(repo, "v0.11.2").should be_true
  end
end
