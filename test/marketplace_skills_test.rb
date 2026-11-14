require 'minitest/autorun'
require 'tmpdir'
require 'stringio'
require_relative '../lib/gent/marketplace_skills'
require_relative '../lib/gent/skills_manager'
require_relative '../lib/gent/config_manager'

class MarketplaceSkillsTest < Minitest::Test
  def setup
    @tmp = File.realpath(Dir.mktmpdir)
    @market = File.join(@tmp, 'market')
    @agent = File.join(@tmp, 'codex-skills')
    @shared = File.join(@tmp, 'shared')
    [@agent, @shared].each { |d| FileUtils.mkdir_p(d) }
  end

  def teardown
    FileUtils.remove_entry(@tmp)
  end

  def skill(name, plugin: 'p1', market: @market)
    dir = File.join(market, 'plugins', plugin, 'skills', name)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, 'SKILL.md'), "# #{name}")
    dir
  end

  def run_sync(**opts)
    MarketplaceSkills.sync(@agent, [@market], shared_dir: @shared, io: StringIO.new, **opts)
  end

  def test_links_new_skills_individually_and_is_idempotent
    a = skill('alpha')
    skill('beta', plugin: 'p2')
    r = run_sync
    assert_equal %w[alpha beta], r.created.sort
    assert_equal a, File.readlink(File.join(@agent, 'alpha'))
    refute File.symlink?(@agent), 'agent dir must stay a real directory'

    r2 = run_sync
    assert_empty r2.created
    assert_equal 2, r2.unchanged.size
  end

  def test_picks_up_skills_added_later
    skill('alpha'); run_sync
    skill('gamma')
    assert_equal ['gamma'], run_sync.created
  end

  def test_preserves_local_dirs_system_unrelated_links_and_shared
    skill('local'); skill('shared-one'); skill('plain')
    FileUtils.mkdir_p(File.join(@agent, 'local'))
    File.write(File.join(@agent, 'local', 'mine.txt'), 'x')
    FileUtils.mkdir_p(File.join(@agent, '.system'))
    other = File.join(@tmp, 'other'); FileUtils.mkdir_p(other)
    File.symlink(other, File.join(@agent, 'unrelated'))
    FileUtils.mkdir_p(File.join(@shared, 'shared-one'))

    r = run_sync(replace: true, prune: true)
    assert_equal ['plain'], r.created
    assert_equal %w[local shared-one], r.conflicts.map(&:first).sort
    assert File.exist?(File.join(@agent, 'local', 'mine.txt'))
    assert Dir.exist?(File.join(@agent, '.system'))
    assert_equal other, File.readlink(File.join(@agent, 'unrelated'))
    refute File.exist?(File.join(@agent, 'shared-one'))
  end

  def test_duplicate_names_reported_and_skipped
    skill('dup', plugin: 'a'); skill('dup', plugin: 'b')
    r = run_sync
    assert_empty r.created
    assert_equal 'dup', r.duplicates.first.first
    assert_equal 2, r.duplicates.first.last.size
  end

  def test_conflicting_link_needs_replace
    src = skill('alpha')
    old = File.join(@tmp, 'old'); FileUtils.mkdir_p(old)
    File.symlink(old, File.join(@agent, 'alpha'))

    r = run_sync
    assert_equal ['alpha'], r.conflicts.map(&:first)
    assert_equal old, File.readlink(File.join(@agent, 'alpha'))

    r = run_sync(replace: true)
    assert_equal ['alpha'], r.replaced
    assert_equal src, File.readlink(File.join(@agent, 'alpha'))
  end

  def test_stale_links_reported_and_removed_only_with_prune
    src = skill('alpha'); run_sync
    FileUtils.rm_rf(src)

    r = run_sync
    assert_equal 1, r.stale.size
    assert_empty r.pruned
    assert File.symlink?(File.join(@agent, 'alpha'))

    r = run_sync(prune: true)
    assert_equal 1, r.pruned.size
    refute File.symlink?(File.join(@agent, 'alpha'))
  end

  def test_refuses_to_write_through_directory_symlink
    skill('alpha')
    FileUtils.rm_rf(@agent)
    File.symlink(@shared, @agent)
    r = run_sync
    assert_empty r.created
    assert_empty Dir.children(@shared)
  end

  def test_path_resolver_merges_config_and_user_file
    gent_dir = File.join(@tmp, 'gent'); FileUtils.mkdir_p(gent_dir)
    File.write(File.join(gent_dir, 'marketplaces.yaml'), YAML.dump('paths' => [@market]))
    cfg = { 'gent_dirs' => { 'global' => File.join(gent_dir, 'rules.md') },
            'marketplace_skill_paths' => ['/cfg/market'] }
    assert_equal ['/cfg/market', @market], ConfigManager::PathResolver.new(cfg, global: true).marketplace_paths
    assert_empty ConfigManager::PathResolver.new(cfg, global: false).marketplace_paths
  end

  def test_skills_manager_sync_reconciles_real_codex_dir
    skill('alpha')
    cfg = { 'gent_dirs' => { 'global' => File.join(@tmp, 'gent', 'rules.md') },
            'gent_skill_dirs' => { 'global' => @shared },
            'skill_dirs' => { 'global' => { 'codex' => @agent } },
            'marketplace_skill_paths' => [@market] }
    resolver = ConfigManager::PathResolver.new(cfg, global: true)
    out, = capture_io { SkillsManager.sync('codex', resolver, global: true) }
    assert_match(/1 linked/, out)
    assert File.symlink?(File.join(@agent, 'alpha'))
    refute File.symlink?(@agent)
  end
end
