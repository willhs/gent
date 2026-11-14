require 'fileutils'
require 'pathname'

# Reconciles individual skill symlinks in an agent's real skills directory
# from local marketplace checkouts (<marketplace>/plugins/*/skills/*/SKILL.md).
#
# Safe by default: it only adds missing links. Replacing conflicting links and
# removing stale links need explicit opt-in (replace: true / prune: true).
# Real files/directories, dot-entries (.system), shared Gent skills and links
# that do not point into a configured marketplace are never modified.
module MarketplaceSkills
  Result = Struct.new(:created, :unchanged, :replaced, :pruned, :conflicts, :duplicates, :stale) do
    def initialize
      super([], [], [], [], [], [], [])
    end
  end

  # => { "skill-name" => [source_dir, ...] } in discovery order
  def self.discover(marketplace_paths)
    found = Hash.new { |h, k| h[k] = [] }
    marketplace_paths.each do |root|
      root = File.expand_path(root)
      Dir.glob(File.join(root, 'plugins', '*', 'skills', '*', 'SKILL.md')).sort.each do |file|
        dir = File.dirname(file)
        found[File.basename(dir)] << dir
      end
    end
    found
  end

  def self.sync(agent_dir, marketplace_paths, shared_dir: nil, replace: false, prune: false, io: $stdout)
    agent_dir = File.expand_path(agent_dir)
    roots = marketplace_paths.map { |p| File.expand_path(p) }
    result = Result.new

    if File.symlink?(agent_dir)
      io.puts "Skipping marketplace skills: #{agent_dir} is a directory symlink (would write into its target)"
      return result
    end

    skills = discover(roots)
    shared = shared_dir && Dir.exist?(shared_dir) ? Dir.children(shared_dir) : []
    FileUtils.mkdir_p(agent_dir)

    skills.each do |name, sources|
      if sources.length > 1
        result.duplicates << [name, sources]
        next
      end
      if shared.include?(name)
        result.conflicts << [name, "shared Gent skill with the same name exists"]
        next
      end
      reconcile_link(name, sources.first, agent_dir, replace, result, io)
    end

    find_stale(agent_dir, roots, skills).each do |link|
      result.stale << link
      next unless prune

      File.unlink(link)
      result.pruned << link
    end

    report(result, io, replace, prune)
    result
  end

  def self.reconcile_link(name, source, agent_dir, replace, result, io)
    dest = File.join(agent_dir, name)

    if !File.symlink?(dest) && File.exist?(dest)
      result.conflicts << [name, "#{dest} is a local file/directory (left untouched)"]
    elsif !File.symlink?(dest)
      File.symlink(source, dest)
      result.created << name
    elsif same_target?(dest, source)
      result.unchanged << name
    elsif replace
      File.unlink(dest)
      File.symlink(source, dest)
      result.replaced << name
    else
      result.conflicts << [name, "#{dest} links to #{File.readlink(dest)} (use --replace to relink)"]
    end
  end

  def self.same_target?(link, source)
    File.expand_path(File.readlink(link), File.dirname(link)) == source
  end

  # Symlinks whose target is inside a marketplace root but is no longer a
  # discovered skill. Links elsewhere are unrelated and never listed.
  def self.find_stale(agent_dir, roots, skills)
    live = skills.values.flatten
    Dir.children(agent_dir).sort.map do |entry|
      next if entry.start_with?('.')

      path = File.join(agent_dir, entry)
      next unless File.symlink?(path)

      target = File.expand_path(File.readlink(path), agent_dir)
      next unless roots.any? { |r| target.start_with?(r + File::SEPARATOR) }
      next if live.include?(target)

      path
    end.compact
  end

  def self.report(result, io, replace, prune)
    io.puts "Marketplace skills: #{result.created.size} linked, #{result.unchanged.size} unchanged, " \
            "#{result.replaced.size} replaced, #{result.pruned.size} pruned"
    result.created.each { |n| io.puts "  + #{n}" }
    result.replaced.each { |n| io.puts "  ~ #{n} (replaced)" }
    result.conflicts.each { |n, why| io.puts "  ! conflict #{n}: #{why}" }
    result.duplicates.each do |n, srcs|
      io.puts "  ! duplicate name #{n} (skipped): #{srcs.join(', ')}"
    end
    result.stale.each do |l|
      io.puts "  ? stale link #{l}#{prune ? ' (removed)' : ' (use --prune to remove)'}"
    end
  end
end
