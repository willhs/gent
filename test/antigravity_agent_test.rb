require 'minitest/autorun'
require 'tmpdir'
require 'json'
require 'yaml'
require_relative '../lib/gent/config_manager'
require_relative '../lib/gent/agent_manager'
require_relative '../lib/gent/mcp_manager'

class AntigravityAgentTest < Minitest::Test
  def setup
    @tmp = File.realpath(Dir.mktmpdir)
    @gent_dir = File.join(@tmp, 'gent')
    @gemini_dir = File.join(@tmp, 'gemini', 'config')
    FileUtils.mkdir_p([@gent_dir, @gemini_dir])

    @rules_file = File.join(@gent_dir, 'rules.md')
    File.write(@rules_file, "# Shared rules\n")
    @shared_mcp = File.join(@gent_dir, 'mcp.yaml')
    File.write(@shared_mcp, YAML.dump('playwright' => { 'command' => 'npx', 'args' => ['-y', 'playwright-mcp'] }))
    @agy_mcp = File.join(@gent_dir, 'mcp.antigravity.yaml')
    File.write(@agy_mcp, YAML.dump('steady' => { 'command' => '/usr/local/bin/python3', 'args' => ['/tmp/steady.py'] }))

    @rules_target = File.join(@gemini_dir, 'AGENTS.md')
    @mcp_target = File.join(@gemini_dir, 'mcp_config.json')
    @cfg = {
      'local_configs' => { 'antigravity' => 'AGENTS.md' },
      'global_configs' => { 'antigravity' => @rules_target },
      'gent_dirs' => { 'local' => '.gent/rules.md', 'global' => @rules_file },
      'mcp_configs' => { 'antigravity' => @mcp_target },
      'gent_mcp_dirs' => { 'local' => '.gent/mcp.yaml', 'global' => @shared_mcp },
      'skill_dirs' => { 'global' => {} },
      'gent_skill_dirs' => { 'global' => File.join(@gent_dir, 'skills') }
    }
    @resolver = ConfigManager::PathResolver.new(@cfg, global: true)
  end

  def teardown
    FileUtils.remove_entry(@tmp)
  end

  def test_main_config_includes_antigravity_paths
    cfg = ConfigManager.load_main_config
    assert_equal 'AGENTS.md', cfg['local_configs']['antigravity']
    assert_equal '~/.gemini/config/AGENTS.md', cfg['global_configs']['antigravity']
    assert_equal '~/.gemini/config/mcp_config.json', cfg['mcp_configs']['antigravity']
    assert_equal '~/.gemini/config/skills', cfg['skill_dirs']['global']['antigravity']
    assert_equal '~/.gemini/config/plugins', cfg['antigravity_plugins_dir']
  end

  def test_agy_alias_resolves_to_antigravity
    assert_equal 'antigravity', AgentManager.resolve_alias('agy')
  end

  def test_link_syncs_rules_and_merges_mcp_configs_then_unlink_restores
    File.write(@mcp_target, JSON.pretty_generate('mcpServers' => { 'old' => { 'command' => 'old' } }))

    capture_io { assert AgentManager.link('agy', @resolver, @cfg['mcp_configs'], global: true) }

    assert File.symlink?(@rules_target)
    assert_equal @rules_file, File.realpath(@rules_target)

    synced = JSON.parse(File.read(@mcp_target))
    assert_equal %w[playwright steady], synced['mcpServers'].keys.sort
    assert_equal '/usr/local/bin/python3', synced['mcpServers']['steady']['command']

    capture_io { assert AgentManager.unlink('agy', @resolver, @cfg['mcp_configs'], global: true) }

    refute File.symlink?(@rules_target)
    restored = JSON.parse(File.read(@mcp_target))
    assert_equal ['old'], restored['mcpServers'].keys
  end
end
