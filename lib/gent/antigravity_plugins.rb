require 'fileutils'
require 'json'
require 'yaml'

# Projects Claude Code plugins from local marketplace checkouts
# (<marketplace>/plugins/<name>/.claude-plugin/plugin.json) into Antigravity's
# global plugins directory (~/.gemini/config/plugins/<name>/).
#
# - `skills/`, `references/`, `scripts/`, and `README.md` are symlinked so edits
#   in the marketplace repo take effect immediately with zero duplication.
# - `plugin.json` and `mcp_config.json` are generated in Antigravity's schema
#   (expanding ${HOME} and applying per-machine overrides from
#   ~/.config/gent/antigravity_plugins.yaml).
# - `agents/*.md` are converted to Antigravity subagent frontmatter and native
#   tool names.
# - `hooks/` is omitted (Claude Code hook events/matchers are incompatible).
# - Managed directories carry a `.gent-managed` marker so manually created or
#   Marketplace-installed plugins are never overwritten or pruned.
module AntigravityPlugins
  MARKER = '.gent-managed'.freeze

  ALLOWED_MANIFEST_KEYS = %w[
    name displayName version description author homepage repository logo
    suggestedPrompts disabled
  ].freeze

  ALLOWED_MCP_KEYS = %w[
    command args env cwd url headers disabled variables
  ].freeze

  SYMLINK_ENTRIES = %w[references scripts README.md].freeze

  DEFAULT_AGENT_TOOLS = %w[
    read_file edit_file write_file run_command manage_task search_web
  ].freeze

  TOOL_MAP = {
    'Read' => %w[read_file],
    'Grep' => %w[read_file],
    'Glob' => %w[read_file],
    'LS' => %w[read_file],
    'Edit' => %w[edit_file],
    'MultiEdit' => %w[edit_file],
    'Write' => %w[write_file],
    'Bash' => %w[run_command manage_task],
    'WebSearch' => %w[search_web],
    'WebFetch' => %w[search_web]
  }.freeze

  Result = Struct.new(:synced, :skipped, :pruned, :conflicts, :duplicates, :stale) do
    def initialize
      super([], [], [], [], [], [])
    end
  end

  def self.sync_for(path_resolver, prune: false, io: $stdout)
    plugins_dir = path_resolver.antigravity_plugins_dir
    paths = path_resolver.marketplace_paths
    return nil if plugins_dir.nil? || paths.empty?

    overrides = path_resolver.antigravity_plugins_config
    sync(plugins_dir, paths, overrides: overrides, prune: prune, io: io)
  end

  # => { "plugin-name" => [plugin_dir, ...] }
  def self.discover(marketplace_paths)
    found = Hash.new { |h, k| h[k] = [] }
    marketplace_paths.each do |root|
      root = File.expand_path(root)
      Dir.glob(File.join(root, 'plugins', '*', '.claude-plugin', 'plugin.json')).sort.each do |file|
        plugin_dir = File.dirname(File.dirname(file))
        found[File.basename(plugin_dir)] << plugin_dir
      end
    end
    found
  end

  def self.sync(plugins_dir, marketplace_paths, overrides: {}, prune: false, home: Dir.home, io: $stdout)
    plugins_dir = File.expand_path(plugins_dir)
    result = Result.new
    FileUtils.mkdir_p(plugins_dir)

    discovered = discover(marketplace_paths)
    excluded = Array(overrides['exclude']).map(&:to_s)
    disabled_by_default = Array(overrides['disabled_by_default']).map(&:to_s)
    mcp_overrides = overrides['mcp_overrides'] || {}

    active_names = []

    discovered.each do |name, sources|
      if sources.length > 1
        result.duplicates << [name, sources]
        next
      end
      if excluded.include?(name)
        result.skipped << name
        next
      end

      dest_dir = File.join(plugins_dir, name)
      if File.exist?(dest_dir) && !File.exist?(File.join(dest_dir, MARKER))
        result.conflicts << [name, "#{dest_dir} exists and is not gent-managed (left untouched)"]
        next
      end

      project_plugin(
        name,
        sources.first,
        dest_dir,
        disabled: disabled_by_default.include?(name),
        server_overrides: mcp_overrides[name] || {},
        home: home
      )
      result.synced << name
      active_names << name
    end

    find_stale(plugins_dir, active_names).each do |dir|
      result.stale << dir
      next unless prune

      FileUtils.rm_rf(dir)
      result.pruned << dir
    end

    report(result, io, prune)
    result
  end

  def self.project_plugin(name, src_dir, dest_dir, disabled: false, server_overrides: {}, home: Dir.home)
    FileUtils.mkdir_p(dest_dir)
    File.write(File.join(dest_dir, MARKER), "#{src_dir}\n")

    write_manifest(name, src_dir, dest_dir, disabled: disabled)
    sync_skills_symlink(src_dir, dest_dir)
    SYMLINK_ENTRIES.each { |entry| sync_entry_symlink(src_dir, dest_dir, entry) }
    write_mcp_config(src_dir, dest_dir, server_overrides: server_overrides, home: home)
    sync_agents(src_dir, dest_dir)
  end

  def self.write_manifest(name, src_dir, dest_dir, disabled: false)
    raw = JSON.parse(File.read(File.join(src_dir, '.claude-plugin', 'plugin.json')))
    manifest = raw.select { |k, _| ALLOWED_MANIFEST_KEYS.include?(k) }
    manifest['name'] ||= name
    manifest['disabled'] = true if disabled
    File.write(File.join(dest_dir, 'plugin.json'), "#{JSON.pretty_generate(manifest)}\n")
  end

  def self.sync_skills_symlink(src_dir, dest_dir)
    src_skills = File.join(src_dir, 'skills')
    dest_skills = File.join(dest_dir, 'skills')
    has_skills = Dir.exist?(src_skills) && !Dir.glob(File.join(src_skills, '*', 'SKILL.md')).empty?

    if has_skills
      ensure_symlink(src_skills, dest_skills)
    elsif File.symlink?(dest_skills)
      File.unlink(dest_skills)
    end
  end

  def self.sync_entry_symlink(src_dir, dest_dir, entry)
    src = File.join(src_dir, entry)
    dest = File.join(dest_dir, entry)

    if File.exist?(src)
      ensure_symlink(src, dest)
    elsif File.symlink?(dest)
      File.unlink(dest)
    end
  end

  def self.ensure_symlink(source, dest)
    return if File.symlink?(dest) && File.readlink(dest) == source

    FileUtils.rm_rf(dest) if File.symlink?(dest) || File.exist?(dest)
    File.symlink(source, dest)
  end

  def self.write_mcp_config(src_dir, dest_dir, server_overrides: {}, home: Dir.home)
    src_mcp = File.join(src_dir, '.mcp.json')
    dest_mcp = File.join(dest_dir, 'mcp_config.json')
    servers = {}

    if File.exist?(src_mcp)
      raw = JSON.parse(File.read(src_mcp))
      (raw['mcpServers'] || {}).each do |server_name, cfg|
        next if server_overrides.key?(server_name) && server_overrides[server_name].nil?

        if server_overrides.key?(server_name)
          servers[server_name] = convert_mcp_server(server_overrides[server_name], home: home)
        else
          servers[server_name] = convert_mcp_server(cfg, home: home)
        end
      end
    end

    server_overrides.each do |server_name, cfg|
      next if cfg.nil? || servers.key?(server_name)

      servers[server_name] = convert_mcp_server(cfg, home: home)
    end

    if servers.empty?
      File.delete(dest_mcp) if File.exist?(dest_mcp)
    else
      File.write(dest_mcp, "#{JSON.pretty_generate('mcpServers' => servers)}\n")
    end
  end

  def self.convert_mcp_server(cfg, home: Dir.home)
    out = {}
    ALLOWED_MCP_KEYS.each do |key|
      next unless cfg.key?(key)

      val = cfg[key]
      if key == 'env' && val.is_a?(Hash)
        cleaned = convert_env(val, home: home)
        out['env'] = cleaned unless cleaned.empty?
      else
        out[key] = expand_placeholders(val, home: home)
      end
    end
    out
  end

  def self.convert_env(env_hash, home: Dir.home)
    env_hash.each_with_object({}) do |(k, v), acc|
      str = v.to_s
      # Drop pure passthrough entries ("X": "${X}" or "$X"); stdio servers inherit env.
      next if str == "${#{k}}" || str == "$#{k}" || str == "${env:#{k}}"

      acc[k] = expand_placeholders(str, home: home)
    end
  end

  def self.expand_placeholders(value, home: Dir.home)
    case value
    when String
      value
        .gsub('${HOME}', home)
        .gsub(/\$\{[A-Za-z_][A-Za-z0-9_]*:-([^}]*)\}/, '\1')
    when Array
      value.map { |item| expand_placeholders(item, home: home) }
    when Hash
      value.transform_values { |v| expand_placeholders(v, home: home) }
    else
      value
    end
  end

  def self.sync_agents(src_dir, dest_dir)
    src_agents_dir = File.join(src_dir, 'agents')
    dest_agents_dir = File.join(dest_dir, 'agents')
    src_files = Dir.exist?(src_agents_dir) ? Dir.glob(File.join(src_agents_dir, '*.md')).sort : []

    if src_files.empty?
      FileUtils.rm_rf(dest_agents_dir) if Dir.exist?(dest_agents_dir)
      return
    end

    FileUtils.mkdir_p(dest_agents_dir)
    written = []
    src_files.each do |src_file|
      filename = File.basename(src_file)
      File.write(File.join(dest_agents_dir, filename), convert_agent(src_file))
      written << filename
    end

    Dir.children(dest_agents_dir).each do |existing|
      next if written.include?(existing)

      File.delete(File.join(dest_agents_dir, existing))
    end
  end

  def self.convert_agent(src_file)
    text = File.read(src_file)
    fm, body = split_frontmatter(text)
    name = (fm['name'] || File.basename(src_file, '.md')).to_s
    description = (fm['description'] || '').to_s.strip
    raw_tools = parse_tools_list(fm['tools'])
    tools = map_agent_tools(raw_tools)

    had_lsp_or_toolsearch = raw_tools.any? { |t| t == 'LSP' || t == 'ToolSearch' }
    converted_body = body.lstrip
    if had_lsp_or_toolsearch
      note = "> Note: Running in Antigravity — ignore any `ToolSearch` or `LSP` tool references below; use `read_file` and `run_command` (`rg`) instead.\n\n"
      converted_body = note + converted_body
    end

    frontmatter = {
      'name' => name,
      'description' => description,
      'subagent' => true,
      'mainAgent' => false,
      'tools' => tools
    }

    yaml_lines = [
      '---',
      "name: #{yaml_scalar(frontmatter['name'])}",
      "description: #{yaml_scalar(frontmatter['description'])}",
      'subagent: true',
      'mainAgent: false',
      "tools: [#{tools.join(', ')}]",
      '---',
      ''
    ]
    "#{yaml_lines.join("\n")}#{converted_body}"
  end

  def self.split_frontmatter(text)
    if text.start_with?("---\n")
      parts = text.split("\n---\n", 2)
      if parts.length == 2
        fm = YAML.safe_load(parts[0].sub(/\A---\n/, '')) || {}
        return [fm, parts[1]]
      end
    end
    [{}, text]
  end

  def self.parse_tools_list(raw)
    case raw
    when Array
      raw.map { |t| t.to_s.strip }.reject(&:empty?)
    when String
      raw.split(',').map(&:strip).reject(&:empty?)
    else
      []
    end
  end

  def self.map_agent_tools(raw_tools)
    return DEFAULT_AGENT_TOOLS.dup if raw_tools.empty?

    mapped = raw_tools.flat_map { |tool| TOOL_MAP.fetch(tool, []) }.uniq
    mapped.empty? ? %w[read_file] : mapped
  end

  def self.yaml_scalar(str)
    return str if str.match?(/\A[A-Za-z0-9_.-]+\z/)

    JSON.generate(str)
  end

  def self.find_stale(plugins_dir, active_names)
    return [] unless Dir.exist?(plugins_dir)

    Dir.children(plugins_dir).sort.filter_map do |entry|
      next if entry.start_with?('.')
      next if active_names.include?(entry)

      dir = File.join(plugins_dir, entry)
      next unless Dir.exist?(dir) && File.exist?(File.join(dir, MARKER))

      dir
    end
  end

  def self.report(result, io, prune)
    io.puts "Antigravity plugins: #{result.synced.size} synced, #{result.skipped.size} excluded, #{result.pruned.size} pruned"
    result.conflicts.each { |n, why| io.puts "  ! conflict #{n}: #{why}" }
    result.duplicates.each do |n, srcs|
      io.puts "  ! duplicate plugin #{n} (skipped): #{srcs.join(', ')}"
    end
    result.stale.each do |dir|
      io.puts "  ? stale plugin #{dir}#{prune ? ' (removed)' : ' (use --prune to remove)'}"
    end
  end
end
