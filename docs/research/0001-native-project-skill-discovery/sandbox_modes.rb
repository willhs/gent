# Does a sandbox setting change what is discovered? Same fixture, disposable
# homes and mock model as the probe. macOS; Pi has no sandbox setting.
#
#   ruby docs/research/0001-native-project-skill-discovery/sandbox_modes.rb
require_relative '../../../script/skill_discovery_probe'
P = SkillDiscoveryProbe

claude = ->(on) { ['--settings', %({"sandbox":{"enabled":#{on}}})] }
RUNS = [['codex', 'read-only', ['-s', 'read-only']],
        ['codex', 'workspace-write', ['-s', 'workspace-write']],
        ['claude', 'sandbox off', claude.(false)],
        ['claude', 'sandbox on', claude.(true)]].freeze

P.with_tmp do |tmp|
  fx = P::Fixture.new(File.join(tmp, 'real'), 'real')
  launcher = P::Launcher.new(tmp)
  note = File.join(fx.worktree, 'child', 'note.txt')
  places = { 'root' => fx.worktree, 'child' => File.join(fx.worktree, 'child'), 'parent' => fx.workspace }
  RUNS.each do |runtime, label, extra|
    places.each do |where, cwd|
      next if runtime == 'codex' && where == 'parent' # see codex_parent_read.rb

      o = launcher.observe(runtime, label, where, cwd, names: fx.names, read: note, extra: extra)
      seen = o.error || "first=#{o.before.sort} added=#{(o.after - o.before).sort}"
      puts [runtime, label, where, seen].join(' | ')
    end
  end
end
