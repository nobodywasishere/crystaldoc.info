require "html"
require "uuid"
require "file_utils"

class CrystalDoc::Builder
  Log = ::Log.for(self)

  MAX_DOC_BYTES   = 512_i64 * 1024 * 1024
  MAX_DOC_ENTRIES = 50_000

  getter log = Log
  getter idx : Int32

  def initialize(@idx)
    reclaim_workspaces
  end

  def search_for_jobs(db : Queriable)
    loop do
      Log.info { "#{idx}: Searching for a new job" }
      db.transaction do |tx|
        conn = tx.connection

        jobs = CrystalDoc::DocJob.take(conn)

        if jobs.empty?
          Log.info { "#{idx}: No jobs found." }
          break
        else
          job = jobs.first
        end

        Log.info { "#{idx}: Building docs for #{job.inspect}" }

        repo = CrystalDoc::Queries.repo_from_source(conn, job.source_url).first

        result = build(repo, job.commit_id)

        if result
          CrystalDoc::Queries.mark_version_valid(
            conn, job.commit_id, repo.service, repo.username, repo.project_name
          )
        else
          CrystalDoc::Queries.mark_version_invalid(
            conn, job.commit_id, repo.service, repo.username, repo.project_name
          )
        end
      rescue ex
        Log.error { "#{idx}: Build Exception: #{ex.inspect}\n  #{ex.backtrace.join("\n  ")}" }
        tx.try &.rollback if ex.is_a? PG::Error

        unless job.nil? || repo.nil?
          CrystalDoc::Queries.mark_version_invalid(
            REPO_DB, job.commit_id, repo.service, repo.username, repo.project_name
          )
        end
      end

      sleep(15.seconds)
    end
  end

  def build(repo : Repo, version : String) : Bool
    case repo.build_type
    when "git"
      build_git(repo, version)
    when "crystal"
      build_crystal(repo, version)
    when "fossil"
      build_fossil(repo, version)
    else
      raise "Unknown build type '#{repo.build_type}'"
    end
  end

  def build_git(repo : Repo, version : String) : Bool
    with_workspace(repo, version) do |build_dir, repo_output_dir|
      build_git_inner(repo, version, build_dir, repo_output_dir)
    end
  end

  private def build_git_inner(repo : Repo, version : String, build_dir : String, repo_output_dir : String) : Bool
    Log.info { "#{idx}: Repo output dir: #{repo_output_dir}" }

    unless git_clone_repo(repo.source_url, build_dir).success?
      Log.error { "#{idx}: Failed to clone URL: #{repo.source_url}" }
      raise "Failed to clone URL: #{repo.source_url}"
    end

    unless git_checkout(version, build_dir).success?
      Log.error { "#{idx}: Failed to checkout version #{version}" }
      raise "Failed to checkout version #{version}"
    end

    Log.info { "#{idx}: Removing existing docs folder..." }
    execute("rm", ["-rf", "docs"], build_dir)

    unless shards_install(build_dir).success?
      Log.error { "#{idx}: Failed to install shards" }
      raise "Failed to install shards"
    end

    if execute("test", ["-f", "readme.md"], build_dir).success? && !execute("test", ["-f", "README.md"], build_dir).success?
      Log.info { "#{idx}: Moving readme" }
      execute("mv", ["readme.md", "README.md"], build_dir)
    end

    unless crystal_doc(repo.path, version, build_dir).success?
      Log.error { "#{idx}: Failed to build docs" }
      raise "Failed to build docs"
    end

    publish_docs(build_dir, repo_output_dir, repo, version)

    true
  end

  def build_crystal(repo : Repo, version : String) : Bool
    with_workspace(repo, version) do |build_dir, repo_output_dir|
      build_crystal_inner(repo, version, build_dir, repo_output_dir)
    end
  end

  private def build_crystal_inner(repo : Repo, version : String, build_dir : String, repo_output_dir : String) : Bool
    Log.info { "#{idx}: Repo output dir: #{repo_output_dir}" }

    unless git_clone_repo(repo.source_url, build_dir).success?
      Log.error { "#{idx}: Failed to clone URL: #{repo.source_url}" }
      raise "Failed to clone URL: #{repo.source_url}"
    end

    unless git_checkout(version, build_dir).success?
      Log.error { "#{idx}: Failed to checkout version #{version}" }
      raise "Failed to checkout version #{version}"
    end

    Log.info { "#{idx}: Removing existing docs folder..." }
    execute("rm", ["-rf", "docs"], build_dir)

    if execute("test", ["-f", "readme.md"], build_dir).success? && !execute("test", ["-f", "README.md"], build_dir).success?
      Log.info { "#{idx}: Moving readme" }
      execute("mv", ["readme.md", "README.md"], build_dir)
    end

    ENV["DOCS_OPTIONS"] = "--json-config-url=#{repo.path}/versions.json --source-refname=#{version} --project-version=#{version}"
    unless execute("make", ["docs"], build_dir).success?
      Log.error { "#{idx}: Failed to build docs" }
      raise "Failed to build docs"
    end

    publish_docs(build_dir, repo_output_dir, repo, version)

    true
  end

  def build_fossil(repo : Repo, version : String) : Bool
    with_workspace(repo, version) do |build_dir, repo_output_dir|
      fossil_file = File.join(File.dirname(build_dir), "repo.fossil")
      build_fossil_inner(repo, version, build_dir, fossil_file, repo_output_dir)
    end
  end

  private def build_fossil_inner(repo : Repo, version : String, build_dir : String, fossil_file : String, repo_output_dir : String) : Bool
    Log.info { "#{idx}: Repo output dir: #{repo_output_dir}" }

    unless fossil_clone(repo.source_url, fossil_file).success?
      Log.error { "#{idx}: Failed to clone repo" }
      raise "Failed to clone repo"
    end

    unless fossil_open(version, fossil_file, build_dir).success?
      Log.error { "#{idx}: Failed to open version" }
      raise "Failed to open version"
    end

    Log.info { "#{idx}: Removing existing docs folder..." }
    execute("rm", ["-rf", "docs"], build_dir)

    unless shards_install(build_dir).success?
      Log.error { "#{idx}: Failed to install shards" }
      raise "Failed to install shards"
    end

    if execute("test", ["-f", "readme.md"], build_dir).success? && !execute("test", ["-f", "README.md"], build_dir).success?
      Log.info { "#{idx}: Moving readme" }
      execute("mv", ["readme.md", "README.md"], build_dir)
    end

    unless crystal_doc(repo.path, version, build_dir).success?
      Log.error { "#{idx}: Failed to build docs" }
      raise "Failed to build docs"
    end

    publish_docs(build_dir, repo_output_dir, repo, version)

    true
  end

  private def workspace_parent : String
    parent = if File.responds_to?(:realpath)
               File.realpath(current_dir)
             else
               File.real_path(current_dir)
             end
    {% if flag?(:linux) %}
      # Firejail mounts fresh filesystems at both /tmp and /var/tmp.
      if parent == "/tmp" || parent.starts_with?("/tmp/") || parent == "/var/tmp" || parent.starts_with?("/var/tmp/")
        parent = File.join(Path.home, ".crystaldoc-workspaces")
        Dir.mkdir_p(parent, 0o700)
      end
    {% end %}
    parent
  end

  # Each service checkout keeps its own lease files, including when Firejail
  # requires the actual workspace to live outside the temporary checkout.
  private def reclaim_workspaces
    Dir.each_child(current_dir) do |name|
      next unless match = /\A\.crystaldoc-lease-([0-9a-f-]{36})\z/.match(name)
      begin
        lease = File.open(name)
      rescue File::NotFoundError
        next
      end
      begin
        begin
          lease.flock_exclusive(blocking: false)
        rescue ex : IO::Error
          next if ex.os_error == Errno::EWOULDBLOCK || ex.os_error == Errno::EAGAIN
          raise ex
        end
        cleanup_workspace(match[1], name)
      ensure
        lease.close
      end
    end
  end

  private def cleanup_workspace(id, lease_path)
    workspace = File.join(workspace_parent, "crystaldoc-build-#{id}")
    unless execute("rm", ["-rf", workspace], current_dir).success?
      Log.error { "#{idx}: Failed to reclaim workspace #{workspace}" }
      return
    end
    File.delete?(lease_path)
  rescue ex : File::Error
    Log.error(exception: ex) { "#{idx}: Failed to reclaim workspace #{workspace}" }
  end

  private def with_workspace(repo, version, &)
    destination = Path["public#{repo.path}/#{version}"].expand.to_s
    loop do
      id = UUID.random.to_s
      lease_path = File.join(current_dir, ".crystaldoc-lease-#{id}")
      File.open(lease_path, "w", perm: 0o600) do |lease|
        lease.flock_exclusive
        # A restarting worker may have reclaimed the lease between open and flock.
        next unless File.exists?(lease_path)
        workspace = File.join(workspace_parent, "crystaldoc-build-#{id}")
        Dir.mkdir(workspace, 0o700)
        begin
          checkout = File.join(workspace, "checkout")
          Dir.mkdir(checkout)
          return yield checkout, destination
        ensure
          cleanup_workspace(id, lease_path)
        end
      end
    end
  rescue ex
    Log.error { "#{idx}: Builder Exception: #{ex.inspect}\n  #{ex.backtrace.join("\n  ")}" }
    if destination
      execute("rm", ["-rf", destination], current_dir)
      execute("mkdir", ["-p", destination], current_dir)
      File.write "#{destination}/index.html", CrystalDoc::Views::BuildFailureTemplate.new(repo.source_url)
    end
    false
  end

  private def publish_docs(build_dir : String, destination : String, repo : Repo, version : String)
    parent = File.dirname(destination)
    Dir.mkdir_p(parent)
    docs = File.join(File.dirname(build_dir), "staged-docs")
    copy_docs(build_dir, docs)
    post_process(docs, repo, version)
    FileUtils.rm_r(destination) if File.info?(destination, follow_symlinks: false)
    # mv also supports installations with public/ on a separate filesystem.
    raise "Failed to publish documentation" unless execute("mv", [docs, destination], current_dir).success?
  end

  # The build has exited before publication starts. Only Crystal's trusted
  # repository builds outside Firejail on the Linux service.
  def copy_docs(build_dir : String, destination : String, *, max_bytes : Int64 = MAX_DOC_BYTES, max_entries : Int32 = MAX_DOC_ENTRIES) : Nil
    docs = File.join(build_dir, "docs")
    raise "Expected a docs directory" unless File.info(docs, follow_symlinks: false).directory?
    raise "Documentation exceeds staging entry limit" if max_entries <= 0
    entries_left = max_entries - 1                      # Include the docs root.
    stage_directory(docs, nil, max_bytes, entries_left) # Preflight the entire tree before writing.
    stage_directory(docs, destination, max_bytes, entries_left)
  end

  private def stage_directory(source : String, destination : String?, bytes_left : Int64, entries_left : Int32) : Tuple(Int64, Int32)
    Dir.mkdir(destination) if destination
    Dir.each_child(source) do |name|
      raise "Documentation exceeds staging entry limit" if entries_left <= 0
      entries_left -= 1
      entry = File.join(source, name)
      target = File.join(destination, name) if destination
      # File::Info does not expose the hard-link count.
      raise File::Error.from_errno("Cannot inspect documentation entry", file: entry) unless LibC.lstat(entry, out stat) == 0
      case File::Info.new(stat).type
      when .directory?
        bytes_left, entries_left = stage_directory(entry, target, bytes_left, entries_left)
      when .file?
        raise "Hard-linked documentation entry: #{entry}" unless stat.st_nlink == 1
        size = stat.st_size
        raise "Documentation exceeds staging limit" if size > bytes_left
        bytes_left -= size
        next unless target
        File.open(entry) do |input|
          File.open(target, "w", perm: input.info.permissions) do |output|
            copied = IO.copy(input, output, size)
            raise "Documentation changed during staging" unless copied == size && input.read_byte.nil?
          end
        end
      else
        raise "Unsupported documentation entry: #{entry}"
      end
    end
    {bytes_left, entries_left}
  end

  private def current_dir : String
    Path["."].expand.to_s
  end

  private def git_clone_repo(source_url : String, folder : String) : Process::Status
    Log.info { "#{idx}: Cloning repo..." }

    stdout = IO::Memory.new
    stderr = IO::Memory.new

    result = Process.run(
      "git",
      ["clone", source_url, folder],
      env: {"GIT_TERMINAL_PROMPT" => "0", "POSTGRES_DB" => ""},
      output: stdout, error: stderr
    )

    Log.info { "#{idx}: git_clone_repo: " + stdout.to_s } unless stdout.to_s.empty?
    Log.error { "#{idx}: git_clone_repo: " + stderr.to_s } unless stderr.to_s.empty? || result.success?

    result
  end

  private def git_checkout(version : String, folder : String) : Process::Status
    Log.info { "#{idx}: Checking out version #{version}..." }

    stdout = IO::Memory.new
    stderr = IO::Memory.new

    result = Process.run(
      "git",
      ["checkout", "--force", version],
      env: {"GIT_TERMINAL_PROMPT" => "0", "POSTGRES_DB" => ""},
      chdir: folder,
      output: stdout, error: stderr
    )

    Log.info { "#{idx}: git_checkout: " + stdout.to_s } unless stdout.to_s.empty?
    Log.error { "#{idx}: git_checkout: " + stderr.to_s } unless stderr.to_s.empty? || result.success?

    result
  end

  private def fossil_clone(source_url : String, filename : String) : Process::Status
    Log.info { "#{idx}: Cloning out fossil repo #{source_url}..." }

    stdout = IO::Memory.new
    stderr = IO::Memory.new

    result = Process.run(
      "fossil",
      [
        "clone",
        source_url,
        "--no-open",
        filename,
      ],
      env: {"POSTGRES_DB" => ""},
      output: stdout, error: stderr
    )

    Log.info { "#{idx}: fossil_clone: " + stdout.to_s } unless stdout.to_s.empty?
    Log.error { "#{idx}: fossil_clone: " + stderr.to_s } unless stderr.to_s.empty? || result.success?

    result
  end

  private def fossil_open(version : String, fossil_file : String, folder : String) : Process::Status
    Log.info { "#{idx}: Open fossil version #{version}..." }

    stdout = IO::Memory.new
    stderr = IO::Memory.new

    result = Process.run(
      "fossil",
      [
        "open",
        fossil_file,
        version,
      ],
      env: {"POSTGRES_DB" => ""},
      chdir: folder,
      output: stdout, error: stderr
    )

    Log.info { "#{idx}: fossil_open: " + stdout.to_s } unless stdout.to_s.empty?
    Log.error { "#{idx}: fossil_open: " + stderr.to_s } unless stderr.to_s.empty? || result.success?

    result
  end

  private def shards_install(folder : String) : Process::Status
    Log.info { "#{idx}: Running shards install..." }

    Dir.mkdir_p("#{folder}/lib")

    safe_execute(
      "shards",
      [
        "install",
        "--skip-postinstall",
        "--skip-executables",
      ],
      folder: folder,
      # Need to be able to create the shard.lock if it doesn't exist
      rw_dirs: [folder],
      ro_dirs: [current_dir, workspace_parent].uniq,
      networking: true
    )
  end

  private def crystal_doc(repo_path : String, version : String, folder : String) : Process::Status
    Log.info { "#{idx}: Building docs..." }

    Dir.mkdir("#{folder}/docs")

    safe_execute(
      "crystal",
      [
        "doc",
        "--json-config-url=#{repo_path}/versions.json",
        "--source-refname=#{version}",
        "--project-version=#{version}",
      ],
      folder: folder,
      rw_dirs: ["#{folder}/docs"],
      ro_dirs: [current_dir, workspace_parent, Path.home.to_s, folder].uniq,
      networking: false
    )
  end

  private def execute(cmd : String, args : Array(String), folder : String) : Process::Status
    stdout = IO::Memory.new
    stderr = IO::Memory.new

    Log.info { "#{idx}: Executing: #{cmd} #{args.join(" ")}" }

    result = Process.run(
      cmd, args,
      chdir: folder,
      env: {"POSTGRES_DB" => ""},
      output: stdout, error: stderr
    )

    Log.info { "#{idx}: execute #{cmd}: " + stdout.to_s } unless stdout.to_s.empty?
    Log.error { "#{idx}: execute #{cmd}: " + stderr.to_s } unless stderr.to_s.empty? || result.success?

    result
  end

  def safe_execute(cmd : String, args : Array(String), folder : String,
                   rw_dirs : Array(String), ro_dirs : Array(String),
                   networking : Bool = false) : Process::Status
    fj_cmd = "firejail"
    fj_args = [
      "--noprofile",
      "--restrict-namespaces",
      "--rlimit-as=3g",
      "--timeout=00:15:00",
    ]

    fj_args += ro_dirs.map { |dir| "--read-only=#{dir}" }
    fj_args += rw_dirs.map { |dir| "--read-write=#{dir}" }

    fj_args += ["--net=none"] unless networking
    fj_args += [
      "--blacklist=#{Path["config.yml"].expand}",
      "--private-tmp",
      "--env=CRYSTAL_CACHE_DIR=/tmp/crystal-cache",
      "--dbus-user=none",
      "--dbus-system=none",
    ]

    {% if flag?(:darwin) %}
      fj_cmd = cmd
      fj_args = args
    {% else %}
      fj_args += [cmd, *args]
    {% end %}

    stdout = IO::Memory.new
    stderr = IO::Memory.new

    Log.info { "#{idx}: Safe executing: firejail #{fj_args.join(" ")}" }

    result = Process.run(fj_cmd, fj_args,
      chdir: folder,
      env: {"POSTGRES_DB" => ""},
      output: stdout, error: stderr
    )

    Log.info { "#{idx}: safe execute #{cmd}: " + stdout.to_s } unless stdout.to_s.empty?
    Log.error { "#{idx}: safe execute #{cmd}: " + stderr.to_s } unless stderr.to_s.empty? || result.success?

    result
  end

  private def post_process(folder : String, repo : Repo, version : String) : Nil
    Log.info { "#{idx}: Post processing..." }

    CrystalDoc::Html.post_process(folder) do |html, _|
      sidebar = html.css(".sidebar").first
      sidebar["style"] = "display: flex; flex-direction: column; padding-top: 8px"

      html.head!.inner_html += <<-HTML
        <script class="crystaldoc-post-process" data-goatcounter="https://crystaldoc-info.goatcounter.com/count" async src="//gc.zgo.at/count.js"></script>
        <noscript class="crystaldoc-post-process">
          <img src="https://crystaldoc-info.goatcounter.com/count?p=#{repo.path}/#{version}">
        </noscript>

        <link class="crystaldoc-post-process" rel="apple-touch-icon" sizes="57x57" href="/assets/apple-icon-57x57.png">
        <link class="crystaldoc-post-process" rel="apple-touch-icon" sizes="60x60" href="/assets/apple-icon-60x60.png">
        <link class="crystaldoc-post-process" rel="apple-touch-icon" sizes="72x72" href="/assets/apple-icon-72x72.png">
        <link class="crystaldoc-post-process" rel="apple-touch-icon" sizes="76x76" href="/assets/apple-icon-76x76.png">
        <link class="crystaldoc-post-process" rel="apple-touch-icon" sizes="114x114" href="/assets/apple-icon-114x114.png">
        <link class="crystaldoc-post-process" rel="apple-touch-icon" sizes="120x120" href="/assets/apple-icon-120x120.png">
        <link class="crystaldoc-post-process" rel="apple-touch-icon" sizes="144x144" href="/assets/apple-icon-144x144.png">
        <link class="crystaldoc-post-process" rel="apple-touch-icon" sizes="152x152" href="/assets/apple-icon-152x152.png">
        <link class="crystaldoc-post-process" rel="apple-touch-icon" sizes="180x180" href="/assets/apple-icon-180x180.png">
        <link class="crystaldoc-post-process" rel="icon" type="image/png" sizes="192x192" href="/assets/android-icon-192x192.png">
        <link class="crystaldoc-post-process" rel="icon" type="image/png" sizes="32x32" href="/assets/favicon-32x32.png">
        <link class="crystaldoc-post-process" rel="icon" type="image/png" sizes="96x96" href="/assets/favicon-96x96.png">
        <link class="crystaldoc-post-process" rel="icon" type="image/png" sizes="16x16" href="/assets/favicon-16x16.png">
        <link class="crystaldoc-post-process" rel="manifest" href="/assets/manifest.json">
        HTML

      sidebar.inner_html += <<-HTML
        <div class="crystaldoc-post-process" style="margin-top: auto; padding: 27px 0 0 30px;">
          <small>
            Generated using Crystal #{Crystal::VERSION}<br>#{Time.utc}
          </small>
        </div>
        HTML

      sidebar_header = html.css(".sidebar-header").first
      sidebar_search_box = sidebar_header.css(".search-box").first
      sidebar_project_summary = sidebar_header.css(".project-summary").first

      shards_info_link = <<-HTML
        <a style="margin: 0 10px 0 0" href='https://shards.info#{repo.path}'>
          Shards.info
        </a>
        HTML

      sidebar_header.inner_html = <<-HTML + sidebar_search_box.to_html + sidebar_project_summary.to_html
        <div class="crystaldoc-info-header crystaldoc-post-process" style="padding: 9px 15px 9px 30px">
          <h1 class="project-name" style="margin: 8px 0 8px 0; color: #F8F4FD">
            <a href="/">CrystalDoc.info</a>
          </h1>
          <div style="margin: 16px 0 0 0">
            <a style="margin: 0 12px 0 0" href="#{repo.source_url}">Source code</a>
            #{shards_info_link}
          </div>
        </div>
        HTML
    end
  end
end
