require 'minitest/autorun'
require 'tmpdir'
require 'stringio'
require 'json'
require 'yaml'
require_relative '../lib/gent/antigravity_plugins'

class AntigravityPluginsTest < Minitest::Test
  def setup
    @tmp = File.realpath(Dir.mktmpdir)
    @market = File.join(@tmp, 'market')
    @plugins_dir = File.join(@tmp, 'agy-plugins')
    FileUtils.mkdir_p([@market, @plugins_dir])
  end

  def teardown
    FileUtils.remove_entry(@tmp)
  end

  def make_plugin(name, manifest: {}, skills: [], mcps: nil, agents: {}, refs: false, hooks: false)
    dir = File.join(@market, 'plugins', name)
    FileUtils.mkdir_p(File.join(dir, '.claude-plugin'))
    data = { 'name' => name, 'version' => '1.0.0', 'description' => "#{name} plugin" }.merge(manifest)
    File.write(File.join(dir, '.claude-plugin', 'plugin.json'), JSON.pretty_generate(data))

    skills.each do |skill_name|
      sdir = File.join(dir, 'skills', skill_name)
      FileUtils.mkdir_p(sdir)
      File.write(File.join(sdir, 'SKILL.md'), "---\nname: #{skill_name}\ndescription: test\n---\n# #{skill_name}\n")
    end

    if mcps
      File.write(File.join(dir, '.mcp.json'), JSON.pretty_generate('mcpServers' => mcps))
    end

    agents.each do |agent_name, content|
      adir = File.join(dir, 'agents')
      FileUtils.mkdir_p(adir)
      File.write(File.join(adir, "#{agent_name}.md"), content)
    end

    if refs
      rdir = File.join(dir, 'references')
      FileUtils.mkdir_p(rdir)
      File.write(File.join(rdir, 'ref.md'), "# ref\n")
    end

    if hooks
      hdir = File.join(dir, 'hooks')
      FileUtils.mkdir_p(hdir)
      File.write(File.join(hdir, 'hooks.json'), '{}')
    end

    dir
  end

  def run_sync(overrides: {}, prune: false)
    AntigravityPlugins.sync(@plugins_dir, [@market], overrides: overrides, prune: prune, home: '/Users/tester', io: StringIO.new)
  end

  def test_projects_plugin_with_copied_skills_converted_mcp_and_agents_without_hooks
    make_plugin(
      'engineering',
      skills: %w[checkpoint],
      refs: true,
      hooks: true,
      mcps: {
        'demo' => {
          'type' => 'stdio',
          'command' => '/usr/local/bin/python3',
          'args' => ['${HOME}/mcp/demo.py'],
          'env' => {
            'API_KEY' => '${API_KEY}',
            'DATA_DIR' => '${HOME}/.demo'
          }
        }
      },
      agents: {
        'reviewer' => <<~MD
          ---
          name: reviewer
          description: Reviews diffs.
          tools: Bash, Read, Grep, LSP, ToolSearch
          model: inherit
          color: yellow
          ---
          Check the diff carefully.
        MD
      }
    )

    r = run_sync
    assert_equal ['engineering'], r.synced

    dest = File.join(@plugins_dir, 'engineering')
    assert File.exist?(File.join(dest, AntigravityPlugins::MARKER))
    refute File.symlink?(File.join(dest, 'skills'))
    assert File.exist?(File.join(dest, 'skills', 'checkpoint', 'SKILL.md'))
    refute File.symlink?(File.join(dest, 'references'))
    assert File.exist?(File.join(dest, 'references', 'ref.md'))
    refute File.exist?(File.join(dest, 'hooks.json'))
    refute File.exist?(File.join(dest, 'hooks'))

    manifest = JSON.parse(File.read(File.join(dest, 'plugin.json')))
    assert_equal 'engineering', manifest['name']
    refute manifest.key?('disabled')

    mcp = JSON.parse(File.read(File.join(dest, 'mcp_config.json')))
    demo = mcp['mcpServers']['demo']
    refute demo.key?('type')
    assert_equal ['/Users/tester/mcp/demo.py'], demo['args']
    assert_equal({ 'DATA_DIR' => '/Users/tester/.demo' }, demo['env'])

    agent = File.read(File.join(dest, 'agents', 'reviewer.md'))
    assert_includes agent, 'subagent: true'
    assert_includes agent, 'mainAgent: false'
    assert_includes agent, 'tools: [run_command, manage_task, read_file]'
    refute_includes agent, 'model:'
    refute_includes agent, 'color:'
    assert_includes agent, 'ignore any `ToolSearch` or `LSP` tool references'
  end

  def test_applies_disabled_by_default_exclude_and_mcp_overrides
    make_plugin('media', mcps: { 'plex' => { 'command' => 'py', 'args' => ['${HOME}/plex.py'] } })
    make_plugin('planning', mcps: {
      'steady' => { 'type' => 'http', 'url' => '${STEADY_URL:-https://steady.example/mcp}', 'headersHelper' => 'echo hi' },
      'dropme' => { 'command' => 'old' }
    })
    make_plugin('skip-me', skills: %w[one])

    overrides = {
      'disabled_by_default' => ['media'],
      'exclude' => ['skip-me'],
      'mcp_overrides' => {
        'planning' => {
          'steady' => { 'command' => '/usr/local/bin/python3', 'args' => ['/local/steady.py'] },
          'dropme' => nil
        }
      }
    }

    r = run_sync(overrides: overrides)
    assert_equal %w[media planning], r.synced.sort
    assert_equal ['skip-me'], r.skipped

    media_manifest = JSON.parse(File.read(File.join(@plugins_dir, 'media', 'plugin.json')))
    assert_equal true, media_manifest['disabled']

    planning_mcp = JSON.parse(File.read(File.join(@plugins_dir, 'planning', 'mcp_config.json')))
    assert_equal ['steady'], planning_mcp['mcpServers'].keys
    assert_equal '/local/steady.py', planning_mcp['mcpServers']['steady']['args'].first
    refute File.exist?(File.join(@plugins_dir, 'skip-me'))
  end

  def test_preserves_unmanaged_plugins_and_prunes_only_stale_managed_ones
    make_plugin('alpha', skills: %w[one])
    run_sync

    manual = File.join(@plugins_dir, 'manual-plugin')
    FileUtils.mkdir_p(manual)
    File.write(File.join(manual, 'plugin.json'), '{"name":"manual-plugin"}')

    # Conflict if a marketplace plugin collides with an unmanaged dir
    make_plugin('manual-plugin', skills: %w[two])
    # Remove alpha from marketplace so it becomes stale
    FileUtils.rm_rf(File.join(@market, 'plugins', 'alpha'))

    r = run_sync(prune: false)
    assert_equal ['manual-plugin'], r.conflicts.map(&:first)
    assert_equal 1, r.stale.size
    assert_empty r.pruned
    assert Dir.exist?(File.join(@plugins_dir, 'alpha'))

    r2 = run_sync(prune: true)
    assert_equal 1, r2.pruned.size
    refute Dir.exist?(File.join(@plugins_dir, 'alpha'))
    assert Dir.exist?(manual)
  end
end
