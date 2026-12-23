# Codex started above the repo, after it reads a repo file. `codex exec` refuses
# to start there, so this runs the turn through `codex app-server`, with the same
# disposable home and mock model as the probe.
#
#   ruby docs/research/0001-native-project-skill-discovery/codex_parent_read.rb
require_relative '../../../script/skill_discovery_probe'
P = SkillDiscoveryProbe

P.with_tmp do |tmp|
  fx = P::Fixture.new(File.join(tmp, 'real'), 'real')
  launcher = P::Launcher.new(tmp)
  [['parent workspace', fx.workspace, File.join(fx.worktree, 'child', 'note.txt')],
   ['parent workspace, reads repo/top.txt', fx.workspace, File.join(fx.worktree, 'top.txt')],
   ['worktree root (control)', fx.worktree, File.join(fx.worktree, 'child', 'note.txt')]].each do |label, cwd, read|
    model = P::MockModel.new(read)
    home = File.join(tmp, "h#{model.port}")
    codex_home = File.join(home, '.codex')
    FileUtils.mkdir_p(codex_home)
    File.write(File.join(codex_home, 'config.toml'), <<~TOML)
      model = "mock-model"
      model_provider = "mock"
      check_for_update_on_startup = false
      [analytics]
      enabled = false
      [model_providers.mock]
      name = "mock"
      base_url = "http://127.0.0.1:#{model.port}/v1"
      wire_api = "responses"
      [projects.#{cwd.to_json}]
      trust_level = "trusted"
    TOML
    env = launcher.send(:env, home, 'CODEX_HOME' => codex_home)
    input = [{ id: 1, method: 'initialize', params: { clientInfo: { name: 'probe', version: '0' } } },
             { method: 'initialized' },
             { id: 2, method: 'thread/start', params: { cwd: cwd } }]
    Timeout.timeout(45) do
      launcher.send(:each_json, env, ['codex', 'app-server'], cwd, input) do |event, stdin|
        puts "  error: #{event['error']}" if event['error']
        if event['id'] == 2 && event['result']
          stdin.puts(JSON.generate(id: 3, method: 'turn/start', params: {
            threadId: event['result']['thread']['id'], input: [{ type: 'text', text: 'probe' }] }))
        end
        puts "  server request: #{event['method']}" if event['id'] && event['method']
        event['method'] == 'turn/completed' || !event['error'].nil?
      end
    end
    seen = ->(b) { fx.names.select { |n| b =~ /(?<![\w-])#{n}(?![\w-])/ } }
    first, last = model.bodies.first.to_s, model.bodies.last.to_s
    puts "#{label}: prompts=#{model.bodies.size} read_happened=#{last.include?(P::NOTE)}"
    puts "  first=#{seen.(first)}"
    puts "  added=#{seen.(last) - seen.(first)}"
    model.close
  end
end
