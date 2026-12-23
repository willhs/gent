#!/usr/bin/env ruby
# Asks Claude Code, Codex and Pi which project skills they discover natively.
#
#   ruby script/skill_discovery_probe.rb matrix [--json FILE]
#   ruby script/skill_discovery_probe.rb check PROJECT_DIR
#
# `matrix` builds a throwaway repo, linked worktree and parent workspace full of
# inert marker skills, launches each CLI in each place, and prints what it saw.
# `check` copies only PROJECT_DIR's skill directories into a throwaway repo and
# exits 1 unless every runtime discovers every skill in .gent/skills.
#
# Safe to run: each CLI gets an empty disposable home and a scrubbed environment,
# and talks to a mock model on 127.0.0.1, so no login, credit or real config is
# used. Trust is granted only inside the disposable homes, for the fixture.
#
# Set CLAUDE_BIN, CODEX_BIN or PI_BIN to probe another install.
# A runtime that is missing or fails is reported as "unknown", never as "no".

require 'fileutils'
require 'json'
require 'open3'
require 'pathname'
require 'socket'
require 'timeout'
require 'tmpdir'

module SkillDiscoveryProbe
  RUNTIMES = %w[claude codex pi].freeze
  SKILL_DIRS = %w[.claude/skills .codex/skills .agents/skills .pi/skills].freeze
  CENTRAL_DIR = '.gent/skills'.freeze
  TIMEOUT = 45
  WORKERS = 4
  NOTE = 'gent probe plain note'.freeze

  # One launch. `listed` maps skill name => paths from the runtime's own listing
  # (Claude lists names only, so its paths are empty). `before` and `after` are
  # the names in the model request before and after a file was read; `after` is
  # nil when no turn was run. `error` set means the state was not observed.
  Observation = Struct.new(:runtime, :scenario, :launch, :listed, :before, :after, :error,
                           keyword_init: true)

  # Plays one scripted turn: ask to read a file, then finish.
  class MockModel
    attr_reader :port, :bodies

    def initialize(read_path)
      @read_path = read_path
      @bodies = []
      @server = TCPServer.new('127.0.0.1', 0)
      @port = @server.addr[1]
      @thread = Thread.new { loop { Thread.new(@server.accept) { |s| serve(s) } } }
      @thread.report_on_exception = false
    end

    def close
      @thread.kill
      @server.close
    end

    private

    def serve(socket)
      verb, path = socket.gets.to_s.split
      headers = {}
      while (line = socket.gets) && line != "\r\n"
        key, value = line.split(':', 2)
        headers[key.downcase] = value.strip
      end
      body = socket.read(headers['content-length'].to_i).to_s
      reply(socket, verb, path.to_s, body)
    rescue IOError, SystemCallError, JSON::ParserError
      nil
    ensure
      socket.close unless socket.closed?
    end

    def reply(socket, verb, path, body)
      unless verb == 'POST' && path =~ %r{/(messages|responses)(\?|\z)}
        return socket.write("HTTP/1.1 404 Not Found\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}")
      end

      request = JSON.parse(body)
      tools = tool_names(request)
      # Side requests (titles and the like) carry no tools.
      @bodies << body unless tools.empty?
      events = path.include?('/messages') ? anthropic(tools, body) : responses(tools, body)
      sse = events.map { |e| "event: #{e[:type]}\ndata: #{JSON.generate(e)}\n\n" }.join
      socket.write("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" \
                   "Content-Length: #{sse.bytesize}\r\nConnection: close\r\n\r\n#{sse}")
    end

    def tool_names(request)
      Array(request['tools']).map { |t| t['name'] || t['type'] }
    end

    def anthropic(tools, body)
      reader = (tools & %w[Read read]).first
      reader = nil if body.include?('"tool_result"')
      input = reader == 'Read' ? { file_path: @read_path } : { path: @read_path }
      block, delta, stop =
        if reader
          [{ type: 'tool_use', id: 'toolu_probe', name: reader, input: {} },
           { type: 'input_json_delta', partial_json: JSON.generate(input) }, 'tool_use']
        else
          [{ type: 'text', text: '' }, { type: 'text_delta', text: 'done' }, 'end_turn']
        end
      message = { id: 'msg_probe', type: 'message', role: 'assistant', model: 'mock', content: [],
                  stop_reason: nil, stop_sequence: nil, usage: { input_tokens: 1, output_tokens: 1 } }
      [{ type: 'message_start', message: message },
       { type: 'content_block_start', index: 0, content_block: block },
       { type: 'content_block_delta', index: 0, delta: delta },
       { type: 'content_block_stop', index: 0 },
       { type: 'message_delta', delta: { stop_reason: stop, stop_sequence: nil }, usage: { output_tokens: 1 } },
       { type: 'message_stop' }]
    end

    def responses(tools, body)
      command = "cat '#{@read_path}'"
      args = { 'exec_command' => { cmd: command }, 'shell_command' => { command: command },
               'shell' => { command: ['cat', @read_path] } }
      reader = (tools & args.keys).first
      reader = nil if body.include?('"function_call_output"')
      item =
        if reader
          { type: 'function_call', id: 'fc_probe', call_id: 'call_probe', name: reader,
            arguments: JSON.generate(args[reader]) }
        else
          { type: 'message', id: 'msg_probe', role: 'assistant', content: [{ type: 'output_text', text: 'done' }] }
        end
      usage = { input_tokens: 1, output_tokens: 1, total_tokens: 2 }
      [{ type: 'response.created', response: { id: 'resp_probe' } },
       { type: 'response.output_item.done', output_index: 0, item: item },
       { type: 'response.completed', response: { id: 'resp_probe', usage: usage } }]
    end
  end

  # Launches one CLI in one directory with a disposable home.
  class Launcher
    def initialize(tmp)
      @tmp = tmp
      @mutex = Mutex.new
      @count = 0
    end

    def bin(runtime)
      ENV["#{runtime.upcase}_BIN"] || runtime
    end

    def version(runtime)
      out, = Open3.capture2e(env(new_home), bin(runtime), '--version', unsetenv_others: true)
      out[/\d+\.\d+\.\d+/] || 'unknown'
    rescue SystemCallError
      'not installed'
    end

    # names: the skill names to look for. trusted: whether the disposable home
    # trusts cwd. turn: false (Codex only) renders the prompt without running it.
    def observe(runtime, scenario, launch, cwd, names:, read:, trusted: true, turn: true, extra: [])
      result = Observation.new(runtime: runtime, scenario: scenario, launch: launch)
      model = MockModel.new(read)
      home = new_home
      listed = Timeout.timeout(TIMEOUT) { send(runtime, home, cwd, model, trusted: trusted, turn: turn, extra: extra) }
      result.listed = listed.select { |name, _| names.include?(name) }
      wanted = turn ? 2 : 1
      raise "expected #{wanted} prompts, saw #{model.bodies.size}" if model.bodies.size < wanted
      raise 'the file read did not happen' if turn && !model.bodies.last.include?(NOTE)

      result.before = seen(names, model.bodies.first)
      result.after = seen(names, model.bodies.last) if turn
      result
    rescue StandardError => e
      result.error = "#{e.class}: #{e.message}"
      result
    ensure
      model.close if model
    end

    private

    def seen(names, body)
      names.select { |n| body =~ /(?<![\w-])#{Regexp.escape(n)}(?![\w-])/ }
    end

    def new_home
      id = @mutex.synchronize { @count += 1 }
      File.join(@tmp, 'homes', id.to_s).tap { |d| FileUtils.mkdir_p(d) }
    end

    def env(home, extra = {})
      { 'HOME' => home, 'PATH' => ENV['PATH'], 'TMPDIR' => home, 'LANG' => 'en_US.UTF-8' }.merge(extra)
    end

    # Runs a command and hands each parsed JSON output line to the block, which
    # returns true to stop. The process group is always killed.
    def each_json(environment, command, cwd, input = nil)
      stdin, stdout, waiter = Open3.popen2(environment, *command, chdir: cwd, err: File::NULL,
                                                                  unsetenv_others: true, pgroup: true)
      input ? input.each { |m| stdin.puts(JSON.generate(m)) } : stdin.close
      stdout.each_line do |line|
        event = begin
          JSON.parse(line)
        rescue JSON::ParserError
          next
        end
        break if event.is_a?(Hash) && yield(event, stdin)
      end
    ensure
      begin
        Process.kill('TERM', -waiter.pid) if waiter
      rescue Errno::ESRCH, Errno::EPERM
        nil
      end
      [stdin, stdout].compact.each { |io| io.close unless io.closed? }
    end

    def group(pairs)
      pairs.each_with_object({}) { |(name, path), all| (all[name] ||= []) << path }
    end

    # The stream-json init event lists skill names. There is no path in it.
    def claude(home, cwd, model, extra:, **)
      environment = env(home, 'CLAUDE_CONFIG_DIR' => File.join(home, '.claude'),
                              'ANTHROPIC_API_KEY' => 'probe-not-a-key',
                              'ANTHROPIC_BASE_URL' => "http://127.0.0.1:#{model.port}",
                              'CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC' => '1')
      command = [bin('claude'), '-p', 'probe', '--output-format', 'stream-json', '--verbose',
                 '--no-session-persistence', *extra]
      listed = nil
      each_json(environment, command, cwd) do |event, _|
        listed = event['skills'] if event['subtype'] == 'init'
        event['type'] == 'result'
      end
      raise 'no init event' unless listed

      listed.map { |name| [name, []] }.to_h
    end

    # app-server skills/list gives names, paths and errors; exec gives the prompt.
    def codex(home, cwd, model, trusted:, turn:, extra:)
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
        trust_level = "#{trusted ? 'trusted' : 'untrusted'}"
      TOML
      environment = env(home, 'CODEX_HOME' => codex_home)
      reply = nil
      input = [{ id: 1, method: 'initialize', params: { clientInfo: { name: 'probe', version: '0' } } },
               { method: 'initialized' },
               { id: 2, method: 'skills/list', params: { cwds: [cwd], forceReload: true } }]
      each_json(environment, [bin('codex'), 'app-server'], cwd, input) do |event, _|
        reply = event if event['id'] == 2
      end
      raise "skills/list failed: #{reply.inspect}" unless reply && reply['result']

      if turn
        each_json(environment, [bin('codex'), 'exec', '--json', *extra, 'probe'], cwd) { false }
      else
        out, = Open3.capture2(environment, bin('codex'), 'debug', 'prompt-input', 'probe',
                              chdir: cwd, err: File::NULL, unsetenv_others: true)
        model.bodies << out unless out.empty?
      end
      group(reply['result']['data'].flat_map { |d| d['skills'] }.map { |s| [s['name'], s['path']] })
    end

    def pi(home, cwd, model, trusted:, extra:, **)
      agent = File.join(home, '.pi', 'agent')
      FileUtils.mkdir_p(agent)
      File.write(File.join(agent, 'settings.json'),
                 JSON.generate(defaultProjectTrust: trusted ? 'always' : 'never'))
      File.write(File.join(agent, 'models.json'), JSON.generate(providers: { mock: {
        baseUrl: "http://127.0.0.1:#{model.port}", api: 'anthropic-messages', apiKey: 'probe-not-a-key',
        models: [{ id: 'mock-model' }]
      } }))
      command = [bin('pi'), '--mode', 'rpc', '--no-session', '--provider', 'mock', '--model', 'mock-model', *extra]
      commands = nil
      each_json(env(home, 'PI_OFFLINE' => '1'), command, cwd, [{ id: '1', type: 'get_commands' }]) do |event, stdin|
        if event['command'] == 'get_commands'
          commands = event['data']['commands']
          stdin.puts(JSON.generate(id: '2', type: 'prompt', message: 'probe'))
        end
        event['type'] == 'agent_end'
      end
      raise 'no get_commands reply' unless commands

      group(commands.select { |c| c['source'] == 'skill' }
                    .map { |c| [c['name'].sub('skill:', ''), (c['sourceInfo'] || c)['path']] })
    end
  end

  # Throwaway repo + linked worktree. Every tree holds one uniquely named inert
  # skill per place and directory, so a name alone says where it came from.
  class Fixture
    PLACES = { 'parent' => '', 'root' => 'repo', 'child' => 'repo/child' }.freeze
    attr_reader :root, :names

    # style: 'real', 'dir-link' (skills dir is a link) or 'skill-link' (each skill is).
    def initialize(root, style)
      @root = root
      @style = style
      @names = []
      PLACES.each { |place, _| SKILL_DIRS.each { |dir| add(place, dir) } }
      SKILL_DIRS.each { |dir| Fixture.skill(File.join(primary, dir), name('primary-only', dir)) if style == 'real' }
      @names += SKILL_DIRS.map { |dir| name('primary-only', dir) } if style == 'real'
    end

    def self.skill(dir, name)
      FileUtils.mkdir_p(File.join(dir, name))
      File.write(File.join(dir, name, 'SKILL.md'),
                 "---\nname: #{name}\ndescription: Inert probe marker #{name}\n---\nDo nothing.\n")
    end

    def self.git(dir, *args)
      out, status = Open3.capture2e({ 'GIT_CONFIG_GLOBAL' => '/dev/null' }, 'git', '-C', dir,
                                    '-c', 'user.name=probe', '-c', 'user.email=probe@example.invalid', *args)
      raise "git #{args.first}: #{out}" unless status.success?
    end

    def primary
      File.join(root, 'projects', 'repo')
    end

    def workspace
      File.join(root, 'workspace')
    end

    def worktree
      File.join(workspace, 'repo')
    end

    # A worktree of a commit that has no skill directories at all.
    def bare_worktree
      File.join(root, 'bare', 'repo')
    end

    private

    def name(place, dir)
      "zz-#{place}-#{dir[/\w+/]}"
    end

    def add(place, dir)
      setup_repo unless File.directory?(primary)
      name = name(place, dir)
      @names << name
      base = place == 'parent' ? workspace : File.join(primary, PLACES[place].sub(%r{\Arepo/?}, ''))
      target = File.join(base, dir)
      if @style == 'real'
        Fixture.skill(target, name)
      else
        store = File.join(base, '.store', dir[/\w+/])
        Fixture.skill(store, name)
        link = @style == 'dir-link' ? target : File.join(target, name)
        source = @style == 'dir-link' ? store : File.join(store, name)
        FileUtils.mkdir_p(File.dirname(link))
        File.symlink(Pathname.new(source).relative_path_from(Pathname.new(File.dirname(link))).to_s, link)
      end
      finish_repo if place == 'child' && dir == SKILL_DIRS.last
    end

    def setup_repo
      FileUtils.mkdir_p([workspace, File.join(primary, 'child'), File.dirname(bare_worktree)])
      File.write(File.join(primary, 'child', 'note.txt'), "#{NOTE}\n")
      File.write(File.join(primary, 'top.txt'), "#{NOTE}\n")
      Fixture.git(primary, 'init', '-q')
      Fixture.git(primary, 'add', '-A')
      Fixture.git(primary, 'commit', '-qm', 'no skills')
      Fixture.git(primary, 'worktree', 'add', '-q', '--detach', bare_worktree)
    end

    def finish_repo
      Fixture.git(primary, 'add', '-A')
      Fixture.git(primary, 'commit', '-qm', 'skills')
      Fixture.git(primary, 'worktree', 'add', '-q', '--detach', worktree)
      # Claude puts `git status` in its prompt; keep untracked marker names out of it.
      File.write(File.join(primary, '.git', 'info', 'exclude'), "zz-primary-only-*\n")
    end
  end

  module_function

  def in_parallel(jobs)
    queue = Queue.new
    jobs.each_with_index { |job, i| queue << [i, job] }
    results = Array.new(jobs.size)
    Array.new(WORKERS) do
      Thread.new do
        loop do
          i, job = queue.pop(true)
          results[i] = job.call
        end
      rescue ThreadError
        nil
      end
    end.each(&:join)
    results
  end

  # A repo whose skill directories in `dirs` all link to one .gent/skills.
  def shared_repo(path, dirs)
    Fixture.skill(File.join(path, CENTRAL_DIR), 'zz-shared')
    dirs.each do |dir|
      FileUtils.mkdir_p(File.dirname(File.join(path, dir)))
      File.symlink("../#{CENTRAL_DIR}", File.join(path, dir))
    end
    File.write(File.join(path, 'note.txt'), "#{NOTE}\n")
    Fixture.git(path, 'init', '-q')
    path
  end

  def matrix_jobs(launcher, tmp)
    jobs = []
    real = Fixture.new(File.join(tmp, 'real'), 'real')
    note = ->(tree) { File.join(tree, 'child', 'note.txt') }
    launches = { 'parent workspace' => [real.workspace, real.worktree],
                 'worktree root' => [real.worktree, real.worktree],
                 'worktree child' => [File.join(real.worktree, 'child'), real.worktree],
                 'primary root' => [real.primary, real.primary],
                 'worktree without skill dirs' => [real.bare_worktree, real.bare_worktree] }
    add = lambda do |runtime, scenario, launch, cwd, **opts|
      jobs << -> { launcher.observe(runtime, scenario, launch, cwd, **opts) }
    end

    RUNTIMES.each do |runtime|
      launches.each do |launch, (cwd, tree)|
        # `codex exec` refuses to start outside a git repo; its override is not used here.
        add.call(runtime, 'real', launch, cwd, names: real.names, read: note.call(tree),
                                               turn: !(runtime == 'codex' && cwd == real.workspace))
      end
    end
    add.call('claude', 'real, reads repo/top.txt', 'parent workspace', real.workspace,
             names: real.names, read: File.join(real.worktree, 'top.txt'))
    add.call('claude', 'real, --add-dir repo', 'parent workspace', real.workspace,
             names: real.names, read: note.call(real.worktree), extra: ['--add-dir', real.worktree])

    %w[codex pi].each do |runtime|
      add.call(runtime, 'real, untrusted', 'worktree root', real.worktree, names: real.names,
                                           read: note.call(real.worktree), trusted: false, turn: runtime != 'codex')
    end

    %w[dir-link skill-link].each do |style|
      linked = Fixture.new(File.join(tmp, style), style)
      RUNTIMES.each do |runtime|
        add.call(runtime, style, 'worktree root', linked.worktree, names: linked.names, read: note.call(linked.worktree))
      end
    end

    { 'shared: .claude+.codex' => %w[.claude/skills .codex/skills],
      'shared: .claude+.agents' => %w[.claude/skills .agents/skills],
      'shared: all four' => SKILL_DIRS }.each_with_index do |(scenario, dirs), i|
      repo = shared_repo(File.join(tmp, "shared-#{i}"), dirs)
      RUNTIMES.each do |runtime|
        add.call(runtime, scenario, 'repo root', repo, names: ['zz-shared'], read: File.join(repo, 'note.txt'))
      end
    end
    jobs
  end

  def with_tmp
    tmp = File.realpath(Dir.mktmpdir('gent-skill-probe'))
    yield tmp
  ensure
    FileUtils.remove_entry(tmp) if tmp
  end

  def short(names)
    return 'unknown (no turn run)' if names.nil?

    names.empty? ? '-' : names.map { |n| n.sub('zz-', '') }.join(', ')
  end

  def matrix(json_file)
    with_tmp do |tmp|
      launcher = Launcher.new(tmp)
      versions = RUNTIMES.map { |r| [r, launcher.version(r)] }.to_h
      observations = in_parallel(matrix_jobs(launcher, tmp))
      puts versions.map { |r, v| "#{r} #{v}" }.join(' | '), ''
      puts '| Runtime | Layout | Launched from | Listed at start | In first prompt | Added after nested read |'
      puts '|---|---|---|---|---|---|'
      observations.sort_by.with_index { |o, i| [RUNTIMES.index(o.runtime), i] }.each do |o|
        cells = if o.error
                  ["unknown: #{o.error}", 'unknown', 'unknown']
                else
                  copies = o.listed.map { |n, p| p.size > 1 ? "#{n} x#{p.size}" : n }
                  [short(copies), short(o.before), short(o.after && o.after - o.before)]
                end
        puts "| #{[o.runtime, o.scenario, o.launch, *cells].join(' | ')} |"
      end
      if json_file
        data = { versions: versions, observations: observations.map(&:to_h) }
        File.write(json_file, JSON.pretty_generate(data).gsub(tmp, '<tmp>') + "\n")
      end
      observations.none?(&:error)
    end
  end

  # Copies skill directories only, links intact, so project hooks, settings and
  # extensions never run.
  def copy_skill_layout(project, target)
    [CENTRAL_DIR, *SKILL_DIRS].each do |dir|
      source = File.join(project, dir)
      next unless File.exist?(source) || File.symlink?(source)

      FileUtils.mkdir_p(File.dirname(File.join(target, dir)))
      FileUtils.cp_r(source, File.join(target, dir), preserve: true, dereference_root: false)
    end
    File.write(File.join(target, 'note.txt'), "#{NOTE}\n")
    Fixture.git(target, 'init', '-q')
  end

  # One hash per skill in `central`. Claude names a skill after its directory,
  # Codex and Pi after its frontmatter; Codex needs the exact name SKILL.md.
  def skills_in(central)
    return [] unless File.directory?(central)

    Dir.children(central).sort.map do |dir|
      path = File.join(central, dir)
      file = File.directory?(path) && Dir.children(path).find { |f| f.casecmp('SKILL.md').zero? }
      next unless file

      name = File.read(File.join(path, file))[/^name:\s*["']?([^"'\n]+?)["']?\s*$/, 1] || dir
      { dir: dir, name: name, file: file }
    end.compact
  end

  def check(project)
    skills = skills_in(File.join(project, CENTRAL_DIR))
    if skills.empty?
      puts "No skills in #{File.join(project, CENTRAL_DIR)}: nothing to check"
      return false
    end

    skills.each do |s|
      puts "warning: #{s[:dir]}/#{s[:file]} must be named SKILL.md exactly" unless s[:file] == 'SKILL.md'
      puts "warning: #{s[:dir]} has a different frontmatter name (#{s[:name]})" unless s[:name] == s[:dir]
    end
    with_tmp do |tmp|
      repo = File.join(tmp, 'repo')
      FileUtils.mkdir_p(repo)
      copy_skill_layout(project, repo)
      launcher = Launcher.new(tmp)
      jobs = RUNTIMES.map do |runtime|
        names = skills.map { |s| runtime == 'claude' ? s[:dir] : s[:name] }
        lambda do
          [launcher.observe(runtime, 'check', 'root', repo, names: names, read: File.join(repo, 'note.txt')), names]
        end
      end
      in_parallel(jobs).map { |observed, names| report(launcher, observed, names) }.all?
    end
  end

  def report(launcher, observed, names)
    missing = observed.error ? names : names - (observed.listed.keys & observed.before)
    status = if observed.error then "UNKNOWN #{observed.error}"
             elsif missing.empty? then "ok (#{names.size})"
             else "MISSING #{missing.join(', ')}"
             end
    puts "#{observed.runtime.ljust(7)} #{launcher.version(observed.runtime).ljust(10)} #{status}"
    missing.empty?
  end

  def main(args)
    case args.first
    when 'matrix'
      flag = args.index('--json')
      matrix(flag && args.fetch(flag + 1))
    when 'check'
      check(File.expand_path(args.fetch(1)))
    else
      puts File.readlines(__FILE__).drop(1).take_while { |l| l.start_with?('#') }.map { |l| l.sub(/^# ?/, '') }
      false
    end
  end
end

exit(SkillDiscoveryProbe.main(ARGV) ? 0 : 1) if $PROGRAM_NAME == __FILE__
