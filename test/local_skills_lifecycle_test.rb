require 'minitest/autorun'
require 'fileutils'
require 'open3'
require 'rbconfig'
require 'tmpdir'

# Drives bin/gent in a throwaway project with a throwaway home.
# Tests named known_gap record behaviour that docs/research/0001 recommends
# changing; the fix should flip them.
class LocalSkillsLifecycleTest < Minitest::Test
  GENT = File.expand_path('../bin/gent', __dir__)

  def setup
    @tmp = File.realpath(Dir.mktmpdir)
    @home = File.join(@tmp, 'home')
    @project = File.join(@tmp, 'project')
    FileUtils.mkdir_p([@home, @project])
  end

  def teardown
    assert_empty Dir.children(@home), 'local commands must not touch the home directory'
    FileUtils.remove_entry(@tmp)
  end

  def gent(*args)
    out, status = Open3.capture2e({ 'HOME' => @home }, RbConfig.ruby, GENT, *args, chdir: @project)
    [out, status.success?]
  end

  def path(relative)
    File.join(@project, relative)
  end

  def write(relative, content)
    FileUtils.mkdir_p(File.dirname(path(relative)))
    File.write(path(relative), content)
  end

  def link(relative, target)
    FileUtils.mkdir_p(File.dirname(path(relative)))
    File.symlink(target, path(relative))
  end

  # Relative path => link target or file content, for every file and link.
  def tree
    Dir.glob('**/*', File::FNM_DOTMATCH, base: @project).sort.each_with_object({}) do |entry, all|
      full = path(entry)
      if File.symlink?(full)
        all[entry] = "-> #{File.readlink(full)}"
      elsif File.file?(full)
        all[entry] = File.read(full)
      end
    end
  end

  def test_init_links_claude_skills_and_keeps_existing_rules
    write('AGENTS.md', 'my rules')
    write('.claude/skills/a/SKILL.md', 'A')
    assert gent('init').last

    assert_equal({
                   '.claude/skills' => '-> ../.gent/skills',
                   '.gent/original_configs/claude_code/AGENTS.md' => 'my rules',
                   '.gent/original_configs/skills/claude_code/a/SKILL.md' => 'A',
                   '.gent/rules.md' => 'my rules',
                   '.gent/skills/a/SKILL.md' => 'A',
                   '.windsurfrules' => '-> .gent/rules.md',
                   'AGENTS.md' => '-> .gent/rules.md'
                 }, tree)
  end

  def test_repeating_init_and_sync_changes_nothing
    write('.gent/skills/a/SKILL.md', 'A')
    gent('init')
    first = tree
    assert gent('init').last
    assert gent('sync').last
    assert_equal '-> ../.gent/skills', first['.claude/skills']
    assert_equal first, tree
  end

  # Claude, Codex, Pi and Antigravity share AGENTS.md. The first one links it,
  # and the rest stop at "already a symlink" before reaching their skills.
  def test_known_gap_init_and_sync_link_no_skills_for_codex_or_pi
    write('.gent/skills/a/SKILL.md', 'A')
    gent('init')
    out, = gent('sync')
    assert_equal '-> ../.gent/skills', tree['.claude/skills']
    refute File.exist?(path('.codex/skills'))
    refute File.exist?(path('.pi/skills'))
    refute File.exist?(path('.agents/skills'))
    assert_includes out, "Skills not linked - use 'gent link codex'"

    out, = gent('link', 'codex')
    assert_includes out, 'already a symlink'
    refute File.exist?(path('.codex/skills')), "gent's own advice does not repair it"
  end

  def test_real_skill_directories_of_other_agents_are_left_alone
    write('.codex/skills/b/SKILL.md', 'B')
    write('.agents/skills/c/SKILL.md', 'C')
    gent('init')
    gent('sync')
    assert_equal 'B', tree['.codex/skills/b/SKILL.md']
    assert_equal 'C', tree['.agents/skills/c/SKILL.md']
  end

  def test_init_leaves_a_foreign_skills_link_but_sync_repoints_it
    write('other/x/SKILL.md', 'X')
    link('.claude/skills', '../other')
    gent('init')
    assert_equal '-> ../other', tree['.claude/skills']
    gent('sync')
    assert_equal '-> ../.gent/skills', tree['.claude/skills']
    assert_equal 'X', tree['other/x/SKILL.md']
  end

  def test_unlink_claude_restores_its_originals
    write('AGENTS.md', 'my rules')
    write('.claude/skills/a/SKILL.md', 'A')
    gent('init')
    assert gent('unlink', 'claude').last
    assert_equal 'my rules', tree['AGENTS.md']
    assert_equal 'A', tree['.claude/skills/a/SKILL.md']
    refute File.symlink?(path('.claude/skills'))
  end

  def test_unlink_without_a_backup_leaves_a_copy_of_the_shared_skills
    write('.gent/skills/a/SKILL.md', 'A')
    gent('init')
    gent('unlink', 'claude')
    refute File.symlink?(path('.claude/skills'))
    assert_equal 'A', tree['.claude/skills/a/SKILL.md']
    assert_equal 'A', tree['.gent/skills/a/SKILL.md']
  end

  def test_unlink_leaves_a_real_agents_file_alone
    write('.gent/rules.md', 'shared rules')
    write('AGENTS.md', 'only copy')
    out, ok = gent('unlink', 'codex')
    assert ok
    assert_includes out, 'not a gent link'
    assert_equal 'only copy', tree['AGENTS.md']
  end

  def test_unlink_keeps_the_backup_when_the_agents_file_is_real
    write('.gent/rules.md', 'shared rules')
    write('.gent/original_configs/codex/AGENTS.md', 'backup')
    write('AGENTS.md', 'only copy')
    assert gent('unlink', 'codex').last
    assert_equal 'only copy', tree['AGENTS.md']
    assert_equal 'backup', tree['.gent/original_configs/codex/AGENTS.md']
  end

  def test_unlink_leaves_foreign_links_and_their_targets_alone
    write('.gent/rules.md', 'shared rules')
    write('.gent/original_configs/codex/AGENTS.md', 'backup')
    write('mine.md', 'mine')
    link('hop.md', '.gent/rules.md')

    # A link to another file, a dangling link, and a link that only reaches
    # gent's rules through someone else's link.
    %w[mine.md nowhere.md hop.md].each do |target|
      FileUtils.rm_f(path('AGENTS.md'))
      link('AGENTS.md', target)
      before = tree
      assert gent('unlink', 'codex').last
      assert_equal before, tree.reject { |entry, _| entry.start_with?('.codex') }, target
    end
  end

  def test_unlink_restores_the_original_behind_a_gent_link_only_once
    write('AGENTS.md', 'my rules')
    assert gent('link', 'codex').last
    write('.gent/rules.md', 'shared rules')
    assert gent('unlink', 'codex').last
    assert_equal 'my rules', tree['AGENTS.md']
    refute tree.key?('.gent/original_configs/codex/AGENTS.md')

    assert gent('unlink', 'codex').last
    assert_equal 'my rules', tree['AGENTS.md']
  end

  def test_unlink_removes_an_absolute_link_to_the_gent_rules
    write('.gent/rules.md', 'shared rules')
    link('AGENTS.md', path('.gent/rules.md'))
    assert gent('unlink', 'codex').last
    refute File.symlink?(path('AGENTS.md'))
    assert_equal 'shared rules', tree['AGENTS.md']
  end

  def test_known_gap_init_crashes_on_a_dangling_link
    link('.claude/skills', 'nowhere')
    out, ok = gent('init')
    refute ok
    assert_includes out, 'Errno::EEXIST'
    assert_equal '-> nowhere', tree['.claude/skills']
  end
end
