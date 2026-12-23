require 'minitest/autorun'
require 'fileutils'
require 'json'
require 'net/http'
require 'open3'
require 'rbconfig'
require 'tmpdir'
require_relative '../script/skill_discovery_probe'

# Offline tests of the probe itself. No agent CLI is started.
class SkillDiscoveryProbeTest < Minitest::Test
  PROBE = File.expand_path('../script/skill_discovery_probe.rb', __dir__)
  NO_CLIS = %w[CLAUDE_BIN CODEX_BIN PI_BIN].map { |k| [k, '/nonexistent/cli'] }.to_h

  def setup
    @tmp = File.realpath(Dir.mktmpdir)
  end

  def teardown
    FileUtils.remove_entry(@tmp)
  end

  def skill(dir, name: dir, file: 'SKILL.md')
    FileUtils.mkdir_p(File.join(@tmp, '.gent/skills', dir))
    File.write(File.join(@tmp, '.gent/skills', dir, file), "---\nname: #{name}\ndescription: d\n---\n")
  end

  def check
    out, status = Open3.capture2e(NO_CLIS, RbConfig.ruby, PROBE, 'check', @tmp)
    [out, status.success?]
  end

  def test_missing_cli_is_unknown_and_fails_rather_than_reported_as_not_discovered
    skill('alpha')
    out, ok = check
    refute ok
    assert_equal 3, out.scan('UNKNOWN').size
    refute_includes out, 'MISSING'
  end

  def test_check_warns_about_names_that_only_some_runtimes_accept
    skill('lower', file: 'skill.md')
    skill('dir-name', name: 'other-name')
    skill('fine')
    out, = check
    assert_includes out, 'lower/skill.md must be named SKILL.md exactly'
    assert_includes out, 'dir-name has a different frontmatter name (other-name)'
    refute_includes out, 'fine'
  end

  def test_check_copies_only_skill_directories
    skill('alpha')
    FileUtils.mkdir_p(File.join(@tmp, '.claude'))
    File.write(File.join(@tmp, '.claude/settings.json'), '{}')
    File.symlink('../.gent/skills', File.join(@tmp, '.claude/skills'))
    Dir.mktmpdir do |target|
      SkillDiscoveryProbe.copy_skill_layout(@tmp, target)
      assert_equal ['skills'], Dir.children(File.join(target, '.claude'))
      assert_equal '../.gent/skills', File.readlink(File.join(target, '.claude/skills'))
      assert File.file?(File.join(target, '.claude/skills/alpha/SKILL.md'))
    end
  end

  def test_mock_model_asks_for_the_file_then_finishes
    model = SkillDiscoveryProbe::MockModel.new('/some/note.txt')
    first = post(model, tools: [{ name: 'Read' }], messages: [])
    second = post(model, tools: [{ name: 'Read' }], messages: [{ type: 'tool_result' }])
    assert_includes first, '/some/note.txt'
    assert_includes first, '"stop_reason":"tool_use"'
    assert_includes second, '"stop_reason":"end_turn"'
    assert_equal 2, model.bodies.size
  ensure
    model.close if model
  end

  def post(model, body)
    Net::HTTP.post(URI("http://127.0.0.1:#{model.port}/v1/messages?beta=true"), JSON.generate(body)).body
  end
end
