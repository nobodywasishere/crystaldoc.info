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

  it "reclaims interrupted checkouts and stages once their worker releases the lease" do
    id = UUID.random.to_s
    service = File.join("/tmp", "crystaldoc-service-#{id}")
    Dir.mkdir(service, 0o700)
    parent = {{ flag?(:linux) }} ? File.join(Path.home, ".crystaldoc-workspaces") : service
    Dir.mkdir_p(parent, 0o700)
    workspace = File.join(parent, "crystaldoc-build-#{id}")
    begin
      Dir.cd(service) do
        lease_path = ".crystaldoc-lease-#{id}"
        File.open(lease_path, "w") do |lease|
          lease.flock_exclusive
          Dir.mkdir(workspace, 0o700)
          Dir.mkdir(File.join(workspace, "checkout"))
          Dir.mkdir(File.join(workspace, "staged-docs"))
          # Create descendants by relative name so their full path can exceed PATH_MAX.
          Dir.cd(workspace) do
            component = "x" * 200
            24.times do
              Dir.mkdir(component)
              Dir.cd(component)
            end
          end
          CrystalDoc::Builder.new(1)
          Dir.exists?(File.join(workspace, "checkout")).should be_true
          Dir.exists?(File.join(workspace, "staged-docs")).should be_true
          File.exists?(lease_path).should be_true
        end
        CrystalDoc::Builder.new(1)
        Dir.exists?(workspace).should be_false
        File.exists?(lease_path).should be_false
      end
    ensure
      Process.run("rm", ["-rf", workspace])
      FileUtils.rm_rf(service)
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

private def with_output_tree(&)
  root = File.join(Dir.tempdir, "crystaldoc-output-#{UUID.random}")
  Dir.mkdir(root, 0o700)
  begin
    docs = File.join(root, "docs")
    Dir.mkdir(docs)
    yield root, docs, File.join(root, "staged")
  ensure
    FileUtils.rm_rf(root)
  end
end

describe CrystalDoc::Builder, "#copy_docs" do
  it "copies nested assets and gives the post-processor independent files" do
    with_output_tree do |root, docs, staged|
      Dir.mkdir("#{docs}/assets")
      File.write("#{docs}/assets/.image", Bytes[0, 255])
      File.write("#{docs}/index.html", "original")
      CrystalDoc::Builder.new(0).copy_docs(root, staged)
      File.read("#{staged}/assets/.image").to_slice.should eq(Bytes[0, 255])
      File.write("#{staged}/index.html", "processed")
      File.read("#{docs}/index.html").should eq("original")
    end
  end

  it "counts logical bytes across nested assets before staging any files" do
    with_output_tree do |root, docs, staged|
      Dir.mkdir("#{docs}/assets")
      File.open("#{docs}/assets/image.bin", "w") { |file| file.truncate(4096) }
      File.write("#{docs}/index.html", "abcd")
      builder = CrystalDoc::Builder.new(0)
      expect_raises(Exception, /exceeds staging limit/) do
        builder.copy_docs(root, staged, max_bytes: 4099)
      end
      Dir.exists?(staged).should be_false
      builder.copy_docs(root, staged, max_bytes: 4100)
      File.size("#{staged}/assets/image.bin").should eq(4096)
    end
  end

  it "counts directories and empty files across siblings before creating the stage" do
    with_output_tree do |root, docs, staged|
      %w[a b].each do |name|
        Dir.mkdir("#{docs}/#{name}")
        File.touch("#{docs}/#{name}/empty")
      end
      builder = CrystalDoc::Builder.new(0)
      expect_raises(Exception, /exceeds staging entry limit/) do
        builder.copy_docs(root, staged, max_bytes: 0, max_entries: 4)
      end
      Dir.exists?(staged).should be_false
      builder.copy_docs(root, staged, max_bytes: 0, max_entries: 5)
      File.file?("#{staged}/b/empty").should be_true
    end
  end

  {% for entry in ["index.html", "image.png", "subdir"] %}
    it "rejects a symlink named {{ entry.id }}" do
      with_output_tree do |root, docs, staged|
        canary = File.join(root, "canary")
        File.write(canary, "untouched")
        File.symlink({{ entry }} == "subdir" ? root : canary, File.join(docs, {{ entry }}))
        expect_raises(Exception, /Unsupported documentation entry/) { CrystalDoc::Builder.new(0).copy_docs(root, staged) }
        File.read(canary).should eq("untouched")
        File.info?(File.join(staged, {{ entry }}), follow_symlinks: false).should be_nil
      end
    end
  {% end %}

  it "rejects a linked docs root" do
    with_output_tree do |root, docs, staged|
      Dir.delete(docs)
      File.symlink(root, docs)
      expect_raises(Exception, /Expected a docs directory/) { CrystalDoc::Builder.new(0).copy_docs(root, staged) }
      Dir.exists?(staged).should be_false
    end
  end

  it "rejects hard links and FIFOs" do
    with_output_tree do |root, docs, staged|
      canary = File.join(root, "canary")
      File.write(canary, "untouched")
      File.link(canary, "#{docs}/asset")
      expect_raises(Exception, /Hard-linked/) { CrystalDoc::Builder.new(0).copy_docs(root, staged) }
      File.delete("#{docs}/asset")
      Process.run("mkfifo", ["#{docs}/pipe"]).success?.should be_true
      expect_raises(Exception, /Unsupported/) { CrystalDoc::Builder.new(0).copy_docs(root, staged + "-fifo") }
    end
  end
end
