# frozen_string_literal: true

module Candor
  # Compiles a method's +parameters+ into a dispatch lambda carrying the same parameter kinds, in the
  # same order, and therefore the same +arity+.
  #
  # Rendering switches on a parameter's *kind*, never its name. +Method#parameters+ reports names that
  # cannot be used as parameters (+:_1+), names that are reserved words (+:end+), and entries with no
  # name at all — +[[:req]]+, for both +it+ and a destructuring parameter. A renderer that echoed names
  # would die on most real shapes, and on +it+ it would fail *silently*, emitting arity 0. So every
  # positional, rest, keyrest and block parameter gets a generated name; only keyword names survive,
  # because a keyword name is the calling convention.
  #
  # Those surviving names are the only user input in the generated source, and Ruby lets a parameter
  # shadow anything the source would otherwise reach. So the lambda closes over nothing it could lose:
  # the canonical name is a Symbol literal, +binding()+ is called with parentheses a local cannot
  # shadow, and every generated local is prefixed with a run of underscores no keyword name starts
  # with. Only the sentinel survives as a free variable, and it is created by the rendered source
  # itself, under that same collision-free prefix.
  #
  # The lambda is rendered on one line, so +eval+'s line forges its +source_location+ exactly.
  #
  # The call site it forwards to is one of two shapes. With +via+ it is +via(:name, args…)+, an
  # interceptor that receives the canonical name; without, it is +name(args…)+, calling the body
  # directly. Either way the target is a method name interpolated into +eval+'d source, so
  # {method_name!} gates it first.
  #
  #   Candor::Signature.compile([%i[req a]], name: :greet, via: :__call, source_location: loc)
  #   # => ->(__p0) { __call(:greet, __p0) }
  class Signature
    # Reserved words that are legal keyword parameter names but illegal as a bare reference:
    # +__k[:end] = end+ is a +SyntaxError+.
    RESERVED_WORDS = %w[
      __ENCODING__ __FILE__ __LINE__ alias and begin break case class def do else elsif end ensure
      false for if in module next nil not or redo rescue retry return self super then true undef
      unless until when while yield
    ].to_h { |word| [word, true] }.freeze

    # Kinds whose reported name is the calling convention and must be preserved.
    NAMED_KINDS = { keyreq: true, key: true }.freeze

    # Kinds that may have to be dropped from the forwarded arguments, so the body applies its own default.
    OPTIONAL_KINDS = { opt: true, key: true }.freeze

    # The generated local's name, after the collision-free prefix and before the parameter's index.
    SUFFIXES = { req: "p", opt: "p", rest: "r", keyrest: "kr", block: "b" }.freeze

    # How many optional keywords still dispatch through call sites rather than a Hash. Each one doubles
    # the sites, so four is where a shape nobody writes stops paying for one everybody does.
    KEYWORD_BRANCH_LIMIT = 2

    # Every kind +Method#parameters+ can emit, and the only ones {render} accepts.
    KINDS = %i[req opt rest keyreq key keyrest nokey block].freeze

    # O(1) lookup table backing {KINDS}.
    VALID_KINDS = KINDS.to_h { |kind| [kind, true] }.freeze

    # A name the generated source may call with parentheses. Operators, spaces and everything else a
    # +Symbol+ can hold are rejected before they reach +eval+.
    METHOD_NAME = /\A[a-zA-Z_][a-zA-Z0-9_]*[?!]?\z/

    # A name the generated source may declare as a keyword parameter. Reserved words qualify — the
    # source reads them back through +binding()+ — but a numbered parameter does not.
    KEYWORD_NAME = /\A[a-zA-Z_][a-zA-Z0-9_]*\z/

    # Names Ruby reserves for the numbered block parameters; +->(_1: 1) {}+ is a +SyntaxError+.
    NUMBERED_PARAMETERS = (1..9).to_h { |i| ["_#{i}", true] }.freeze

    # The line numbers +eval+ takes: its +lineno+ is a C +int+, and one outside this range is a
    # +RangeError+ from inside {compile} rather than an +ArgumentError+ from its gate.
    LINE_RANGE = (-(2**31))...(2**31)

    # How the source is spelled, and what the two name gates happen to be spelled as. A consumer builds
    # against {compile}, {render}, {method_name!}, {parameters!} and {source_location!} — which raise — not
    # against the patterns and tables they are written in terms of. Only {KINDS} and {KEYWORD_BRANCH_LIMIT}
    # name something a caller has to know to use the compiler, so only those two stay public.
    private_constant :RESERVED_WORDS, :NAMED_KINDS, :OPTIONAL_KINDS, :SUFFIXES, :VALID_KINDS,
                     :METHOD_NAME, :KEYWORD_NAME, :NUMBERED_PARAMETERS, :LINE_RANGE

    class << self
      # +eval+'s file and line forge the lambda's — and therefore the compiled method's —
      # +source_location+ onto the body the caller supplied.
      #
      # @param parameters [Array<Array>] a *compiled* method's +parameters+; a Proc's would report every
      #   positional as +:opt+ and silently destroy arity strictness
      # @param name [Symbol] the method to call, or — with +via+ — the canonical name handed to it
      # @param source_location [Array(String, Integer)] the body's
      # @param via [Symbol, nil] an interceptor method taking +(name, ...)+; omit to call +name+ directly
      # @return [Proc] a lambda taking the body's parameter kinds and forwarding to the call site
      # @raise [ArgumentError] if the call site's name, the parameter shape or the location is malformed
      def compile(parameters, name:, source_location:, via: nil)
        source = render(parameters, name: name, via: via)
        eval(source, binding, *source_location!(source_location)) # rubocop:disable Security/Eval
      rescue SyntaxError => e
        # {parameters!} sees one entry at a time; only the parser sees the combination — two rests, a
        # duplicate keyword, a block before a positional. A +SyntaxError+ is a +ScriptError+, which a
        # consumer's +rescue+ never catches.
        raise ArgumentError, syntax_error_message(parameters, e)
      end

      # @param parameters [Array<Array>]
      # @param name [Symbol]
      # @param via [Symbol, nil]
      # @return [String] single-line source for a lambda forwarding to the call site
      # @raise [ArgumentError] if the call site's name or the parameter shape is malformed
      def render(parameters, name:, via: nil) = new(parameters, name, via).source

      # The call site is interpolated into +eval+'d source, so its name is a trust boundary rather than
      # a typo check.
      #
      # @param name [Symbol, String]
      # @return [Symbol] the name
      # @raise [ArgumentError] unless the name can be called with parentheses
      def method_name!(name)
        string = name.is_a?(Symbol) ? name.name : name.to_s
        # +:class+ is callable on a receiver and useless here: the generated source calls the site bare,
        # and a bare +class(…)+ is a +SyntaxError+. Say that, rather than "not a callable method name".
        if RESERVED_WORDS.key?(string)
          raise ArgumentError, "#{name.inspect} is a reserved word: the generated source would call it bare"
        end
        raise ArgumentError, "not a callable method name: #{name.inspect}" unless METHOD_NAME.match?(string)

        name.is_a?(Symbol) ? name : string.to_sym
      end

      # A parameter shape reaching {render} from a consumer's override never passed Ruby's parser, so
      # every kind and every keyword name is checked here rather than discovered as a +SyntaxError+.
      #
      # @param parameters [Array<Array>]
      # @return [Array<Array>] the shape
      # @raise [ArgumentError] unless every entry is a known kind, with a usable name where one is required
      def parameters!(parameters)
        raise ArgumentError, "malformed parameters: #{parameters.inspect}" unless parameters.is_a?(Array)

        # +index+, not +find+: a +nil+ entry is malformed, and +find+ would hand back the same +nil+ it
        # returns when every entry is fine. The caller passed the Array; naming the offender saves a bisect.
        index = parameters.index { |entry| !valid_entry?(entry) }
        raise ArgumentError, "malformed parameters: entry #{index} is #{parameters[index].inspect}" if index

        parameters
      end

      # Unlike the two gates above, the location is never interpolated into the generated source: +eval+
      # takes it as a file and a line, not as code. So this is a shape check rather than a trust boundary
      # — with one edge that bites. +eval+'s line is a C +int+, and one outside {LINE_RANGE} raises
      # +RangeError+ from inside {compile}. A consumer reading a shape off an already-installed body only
      # reaches that compile after installing it, so the range is checked here, where it is still cheap.
      #
      # @param source_location [Array(String, Integer)]
      # @return [Array(String, Integer)] the location
      # @raise [ArgumentError] unless it is a [String, Integer] pair whose line +eval+ will take
      def source_location!(source_location)
        file, line = source_location if source_location.is_a?(Array) && source_location.size == 2
        return source_location if file.is_a?(String) && line.is_a?(Integer) && LINE_RANGE.cover?(line)

        raise ArgumentError, "malformed source_location: #{source_location.inspect}; " \
                             "expected a [String, Integer] pair, the line within #{LINE_RANGE}"
      end

      private

      # Whether +name+ is legal directly after +def+ in generated source. Reserved words qualify in
      # Ruby (+def end()+ is legal), while spaces and operators do not.
      #
      # @param name [Symbol]
      # @return [Boolean]
      def def_name?(name) = METHOD_NAME.match?(name.name)

      # Renders a single-line +def+ wrapper for {Definer} after inputs have already passed the gates.
      #
      # @param parameters [Array<Array>]
      # @param def_name [Symbol]
      # @param name [Symbol]
      # @param via [Symbol, nil]
      # @return [String]
      def render_def(parameters, def_name:, name:, via: nil)
        instance = allocate
        instance.send(:setup, parameters, (via || name).to_sym, via ? name.to_sym.inspect : nil)
        instance.send(:def_source, def_name.name)
      end

      # Verifies that rendered +def+ source parses without installing it onto any target.
      #
      # @param source [String]
      # @param parameters [Array<Array>]
      # @return [void]
      # @raise [ArgumentError]
      def check_syntax!(source, parameters)
        RubyVM::InstructionSequence.compile(source)
      rescue SyntaxError => e
        raise ArgumentError, syntax_error_message(parameters, e)
      end

      # @param parameters [Array<Array>]
      # @param error [SyntaxError]
      # @return [String]
      def syntax_error_message(parameters, error)
        "malformed parameters: #{parameters.inspect} (#{error.message.lines.first.strip})"
      end

      # @param entry [Object]
      # @return [Boolean]
      def valid_entry?(entry)
        return false unless entry.is_a?(Array) && VALID_KINDS.key?(entry.first)

        case entry.size
        when 1 then !NAMED_KINDS.key?(entry.first)
        when 2 then valid_name?(entry.first, entry[1])
        else false
        end
      end

      # A keyword name is the one piece of the shape the source carries verbatim; every other name is
      # replaced by a generated one and so may be anything, or nothing.
      #
      # @param kind [Symbol]
      # @param name [Object]
      # @return [Boolean]
      def valid_name?(kind, name)
        return false unless name.is_a?(Symbol)
        return true unless NAMED_KINDS.key?(kind)

        string = name.name
        KEYWORD_NAME.match?(string) && !NUMBERED_PARAMETERS.key?(string)
      end
    end

    # @param parameters [Array<Array>]
    # @param name [Symbol]
    # @param via [Symbol, nil]
    def initialize(parameters, name, via = nil)
      self.class.parameters!(parameters)
      setup(parameters, self.class.method_name!(via || name), via ? name.to_sym.inspect : nil)
    end

    # The sentinel marking an unpassed optional is a local, not a constant: +Module#const_get+ pierces
    # +private_constant+, so a caller could obtain the sentinel and pass it as an argument, silently
    # defeating an optional's default.
    #
    # @return [String]
    def source = "#{@unset} = ::Object.new.freeze; ->(#{declarations}) { #{dispatch} }"

    private

    # @param parameters [Array<Array>]
    # @param target [Symbol]
    # @param literal [String, nil]
    # @return [void]
    def setup(parameters, target, literal)
      @target = target
      # With an interceptor the canonical name leads the argument list, as a literal rather than a free
      # variable a keyword could capture.
      @literal = literal
      @prefix = collision_free_prefix(parameters)
      @unset = "#{@prefix}u"
      @hash = "#{@prefix}k"
      @entries = entries(parameters)
      @optionals = @entries.select { |entry| OPTIONAL_KINDS.key?(entry.first) }
    end

    # Renders a single-line +def+ wrapper using default-expression flags and early returns instead of a
    # closure sentinel. Because nothing closes over an outer local, {Definer} installs an ISEQ method.
    #
    # @param def_name [String]
    # @return [String]
    def def_source(def_name)
      keywords = @optionals.select { |entry| entry.first == :key }
      hash = keywords.size > KEYWORD_BRANCH_LIMIT
      early = early_return_indices(hash)
      "def #{def_name}(#{def_declarations(early)}); #{def_dispatch(early, keywords, hash)}; end"
    end

    # @param parameters [Array<Array>]
    # @return [Array<Array(Symbol, String, Integer)>] each kind paired with its local and index
    def entries(parameters)
      index = -1
      parameters.map do |kind, given|
        index += 1
        [kind, local(kind, given, index), index]
      end
    end

    # No keyword name starts with the returned prefix, so no generated local can be shadowed by one.
    #
    # @param parameters [Array<Array>]
    # @return [String]
    def collision_free_prefix(parameters)
      prefix = +"__"
      parameters.each do |kind, given|
        next unless NAMED_KINDS.key?(kind)

        keyword = given.name
        prefix << "_" while keyword.start_with?(prefix)
      end
      prefix.freeze
    end

    # @param kind [Symbol]
    # @param given [Symbol, nil]
    # @param index [Integer]
    # @return [String]
    def local(kind, given, index) = NAMED_KINDS.key?(kind) ? given.name : "#{@prefix}#{SUFFIXES[kind]}#{index}"

    # @return [String] the lambda's parameter list
    def declarations
      @entries.map { |kind, name, _| lambda_declaration(kind, name) }.join(", ")
    end

    # @param kind [Symbol]
    # @param name [String]
    # @return [String]
    def lambda_declaration(kind, name)
      case kind
      when :opt then "#{name} = #{@unset}"
      when :key then "#{name}: #{@unset}"
      else base_declaration(kind, name)
      end
    end

    # @param early [Hash{Integer => true}]
    # @return [String] the +def+'s parameter list
    def def_declarations(early)
      @entries.map { |entry| def_declaration(entry, early) }.join(", ")
    end

    # @param entry [Array(Symbol, String, Integer)]
    # @param early [Hash{Integer => true}]
    # @return [String]
    def def_declaration(entry, early)
      kind, name, index = entry
      case kind
      when :opt then "#{name} = #{opt_default(entry, early[index])}"
      when :key then "#{name}: #{key_default(entry, early[index])}"
      else base_declaration(kind, name)
      end
    end

    # @param kind [Symbol]
    # @param name [String]
    # @return [String]
    def base_declaration(kind, name)
      case kind
      when :req then name
      when :rest then "*#{name}"
      when :keyreq then "#{name}:"
      when :keyrest then "**#{name}"
      when :nokey then "**nil"
      when :block then "&#{name}"
      end
    end

    # @param entry [Array(Symbol, String, Integer)]
    # @param early [Boolean, nil]
    # @return [String]
    def opt_default(entry, early)
      return "(#{flag(entry)} = true)" unless early

      "(return #{call(@entries[0...entry[2]], false)} if true)"
    end

    # @param entry [Array(Symbol, String, Integer)]
    # @param early [Boolean, nil]
    # @return [String]
    def key_default(entry, early)
      return "(#{flag(entry)} = true)" unless early

      "(return #{branch(@optionals[0...-1], [entry], false, flags: true)} if true)"
    end

    # Parameters in Ruby initialize left to right, so an optional can return early from its default
    # expression only when every parameter needed by the omitted call site is already bound to its left.
    #
    # @param hash [Boolean]
    # @return [Hash{Integer => true}]
    def early_return_indices(hash)
      early = {}
      if !hash && @entries.last&.first == :key
        early[@entries.size - 1] = true
      else
        trailing_opt_indices(early)
      end
      early
    end

    # @param early [Hash{Integer => true}]
    # @return [void]
    def trailing_opt_indices(early)
      index = @entries.size - 1
      index -= 1 while index >= 0 && @entries[index].first == :nokey
      while index >= 0 && @entries[index].first == :opt
        early[index] = true
        index -= 1
      end
    end

    # An optional's default expression is unrecoverable from +parameters+, so an unpassed optional is
    # dropped from the forwarded arguments and the body applies its own default. Which ones were passed
    # is a runtime fact, and {#branch} enumerates it as call sites rather than an Array: nothing is
    # allocated, and every kind around the optionals forwards straight through — a rest as `*r`, a
    # keyrest as `**kw`.
    #
    # Optional *keywords* are independently passed, so enumerating them costs +2**n+ call sites rather
    # than +n + 1+. Past {KEYWORD_BRANCH_LIMIT} of them the source would balloon, so they go through a
    # Hash instead and the branching sees only the positionals.
    #
    # @return [String] the lambda's body
    def dispatch
      keywords = @optionals.select { |entry| entry.first == :key }
      hash = keywords.size > KEYWORD_BRANCH_LIMIT
      statements = hash ? keyword_setup : []
      statements << branch(hash ? @optionals - keywords : @optionals, [], hash)
      statements.join("; ")
    end

    # @param early [Hash{Integer => true}]
    # @param keywords [Array<Array(Symbol, String, Integer)>]
    # @param hash [Boolean]
    # @return [String] the +def+'s body
    def def_dispatch(early, keywords, hash)
      remaining = early.empty? ? @optionals : @optionals.reject { |entry| early[entry[2]] }
      return branch(remaining, [], false, flags: true) unless hash

      statements = keyword_setup(flags: true)
      statements << branch(remaining - keywords, [], true, flags: true)
      statements.join("; ")
    end

    # Ruby fills optional positionals left to right, so an unpassed one guarantees every optional
    # positional after it went unpassed too. The states are a chain of +n + 1+ call sites, not the
    # +2**n+ a subset would need.
    #
    # @param optionals [Array<Array(Symbol, String, Integer)>] those still to be decided
    # @param dropped [Array<Array(Symbol, String, Integer)>] those already known unpassed
    # @param hash [Boolean]
    # @param flags [Boolean]
    # @return [String] a call site, or a ternary choosing between two of them
    def branch(optionals, dropped, hash, flags: false)
      return call(@entries - dropped, hash) if optionals.empty?

      first, *rest = optionals
      trailing = first.first == :opt ? rest.select { |entry| entry.first == :opt } : []
      unpassed = branch(rest - trailing, dropped + [first] + trailing, hash, flags: flags)
      passed = branch(rest, dropped, hash, flags: flags)
      "#{unset_check(first, flags)} ? #{unpassed} : #{passed}"
    end

    # @param entry [Array(Symbol, String, Integer)]
    # @param flags [Boolean]
    # @return [String]
    def unset_check(entry, flags) = flags ? flag(entry) : "#{@unset}.equal?(#{value(entry)})"

    # @param entry [Array(Symbol, String, Integer)]
    # @return [String]
    def flag(entry) = "#{@prefix}u#{entry[2]}"

    # The target takes parentheses and, usually, an argument — neither of which a local of the same name
    # can shadow.
    #
    # @param entries [Array<Array(Symbol, String, Integer)>]
    # @param hash [Boolean]
    # @return [String]
    def call(entries, hash) = "#{@target}(#{[*@literal, *forward(entries, hash)].join(", ")})"

    # @param entry [Array(Symbol, String, Integer)]
    # @return [String] source reading that parameter's value
    def value(entry) = entry.first == :key ? reference(entry[1]) : entry[1]

    # A keyrest is the accumulator rather than a source to merge in: +**+ capture already allocated a Hash the
    # lambda alone owns, and Ruby routes a declared keyword to its own parameter, never into the keyrest — so
    # seeding from it and assigning after is what +{}+ plus +update+ was, one Hash cheaper.
    #
    # @param flags [Boolean]
    # @return [Array<String>]
    def keyword_setup(flags: false)
      keyrest = @entries.find { |kind, *| kind == :keyrest }
      @entries.filter_map do |entry|
        kind, name = entry
        case kind
        when :keyreq then "#{@hash}[:#{name}] = #{reference(name)}"
        when :key then "#{@hash}[:#{name}] = #{reference(name)} unless #{unset_check(entry, flags)}"
        end
      end.unshift("#{@hash} = #{keyrest ? keyrest[1] : "{}"}")
    end

    # @param entries [Array<Array(Symbol, String, Integer)>]
    # @param hash [Boolean]
    # @return [Array<String>] the forwarded arguments
    def forward(entries, hash)
      args = positional_args(entries)
      args.concat(hash ? ["**#{@hash}"] : keyword_args(entries))
      args.concat(block_arg(entries))
    end

    # An +:opt+ appears here only on a call site that passes it: {#dispatch} drops it from the entries
    # of the call site that does not.
    #
    # @param entries [Array<Array(Symbol, String, Integer)>]
    # @return [Array<String>] in declaration order, so a rest keeps its place among the required
    def positional_args(entries)
      entries.filter_map do |kind, name, _|
        case kind
        when :req, :opt then name
        when :rest then "*#{name}"
        end
      end
    end

    # @param entries [Array<Array(Symbol, String, Integer)>]
    # @return [Array<String>]
    def keyword_args(entries)
      entries.filter_map do |kind, name, _|
        case kind
        when :keyreq, :key then "#{name}: #{reference(name)}"
        when :keyrest then "**#{name}"
        end
      end
    end

    # @param entries [Array<Array(Symbol, String, Integer)>]
    # @return [Array<String>] at most one element
    def block_arg(entries) = entries.filter_map { |kind, name, _| "&#{name}" if kind == :block }

    # +binding()+, never bare +binding+: a keyword named +binding+ is a local, and a local shadows the
    # very method this reaches for.
    #
    # @param name [String] a keyword parameter's name
    # @return [String] source reading that keyword's value
    def reference(name) = RESERVED_WORDS.key?(name) ? "binding().local_variable_get(:#{name})" : name
  end
end
