# GEM STUB for tools/inflectdistill.lua (the i18n gem is not installed): only what active_support/i18n.rb touches at
# load time. The :en inflector never calls I18n (Inflections.instance_or_fallback returns before I18n.fallbacks), and
# any other call RAISES, so a use on the singularize path fails loudly instead of answering.
module I18n
  def self.load_path = (@load_path ||= [])
  def self.method_missing(name, *) = raise("i18n stub: I18n.#{name} called")
  def self.respond_to_missing?(*) = false
end
