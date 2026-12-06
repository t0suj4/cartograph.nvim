# tools/inflectdistill.lua's ruby half: load ActiveSupport's inflector from a checkout and dump it as JSON.
#   ruby -I tools/inflect/ruby-stub -I <rails>/activesupport/lib tools/inflect/dump.rb rules
#   ruby … dump.rb oracle < words        (one word per line -> [[word, singular]…])
require "json"
require "active_support/inflector/methods"
inf = ActiveSupport::Inflector.inflections(:en)
case ARGV[0]
when "rules"
  rules = inf.singulars.map do |r, s|
    raise "a String rule #{r.inspect}: outside the dump" unless r.is_a?(Regexp)
    extra = r.options & ~Regexp::IGNORECASE
    raise "rule /#{r.source}/ has options #{r.options}: outside the dump" unless extra.zero?
    [r.source, (r.options & Regexp::IGNORECASE) != 0, s]
  end
  puts JSON.generate({ singulars: rules, uncountables: inf.uncountables.to_a })
when "oracle"
  words = $stdin.read.split("\n").map(&:strip).reject(&:empty?).uniq
  puts JSON.generate(words.map { |w| [w, ActiveSupport::Inflector.singularize(w)] })
when "words"
  # every word ActiveSupport's own inflector tests name (singular and plural sides), from its test-case table
  # (only the word tables are evaluated: the whole module also builds SafeBuffer cases this load does not provide)
  src = File.read(File.join(ARGV[1], "test/inflector_test_cases.rb"))
  ws = []
  %w[SingularToPlural Irregularities].each do |t|
    body = src[/^  #{t} = (\{.*?^  \})/m, 1] or next
    ws.concat(eval(body).flat_map { |s, p| [s, p] })
  end
  puts ws.uniq.select { |w| w.match?(/\A[a-z_]+\z/) }
else
  abort "usage: dump.rb rules|oracle|words <activesupport dir>"
end
