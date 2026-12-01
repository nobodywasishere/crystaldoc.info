require "../spec_helper"

describe CrystalDoc::Views do
  describe CrystalDoc::Views::StyleTemplate do
    it "renders to a string" do
      CrystalDoc::Views::StyleTemplate.new.to_s.should be_a(String)
    end
  end

  describe CrystalDoc::Views::BuildFailureTemplate do
    it "renders to a string" do
      CrystalDoc::Views::BuildFailureTemplate.new("https://source_url").to_s.should be_a(String)
    end
  end

  describe CrystalDoc::Views::RepoList do
    it "renders to a string" do
      repo_list = [CrystalDoc::Repo.new(0, "service", "username", "project_name", "source_url")]
      repo_data = Hash(CrystalDoc::Repo, CrystalDoc::Ext::Data?).new
      CrystalDoc::Views::RepoList.new(repo_list, repo_data).to_s.should be_a(String)
    end

    it "preserves significant decimal digits in star counts" do
      repo = CrystalDoc::Repo.new(1, "github", "owner", "project", "source_url")
      repo_data = Hash(CrystalDoc::Repo, CrystalDoc::Ext::Data?).new
      {1_080 => "1.08k", 18_000 => "18k"}.each do |stars, label|
        repo_data[repo] = CrystalDoc::Ext::Data.new(stars, false)
        CrystalDoc::Views::RepoList.new([repo], repo_data).to_s.should contain(">#{label} &#x2B50;</span>")
      end
    end
  end

  describe "#format_span" do
    it "formats time spans" do
      views = CrystalDoc::Views

      views.format_span(
        Time::Span.new(seconds: 1)
      ).should eq("00:00:01")
      views.format_span(
        Time::Span.new(minutes: 2, seconds: 1)
      ).should eq("00:02:01")
      views.format_span(
        Time::Span.new(hours: 3, minutes: 2, seconds: 1)
      ).should eq("03:02:01")
      views.format_span(
        Time::Span.new(days: 4, hours: 3, minutes: 2, seconds: 1)
      ).should eq("4d 03:02:01")
    end
  end
end
