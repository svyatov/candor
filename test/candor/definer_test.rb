# frozen_string_literal: true

require "test_helper"

# The fabricator's lifecycle: what it accepts, what it refuses, and what it leaves behind.
class DefinerTest < CandorTest
  # An interceptor of briefly's shape: `__call(name, ...)`, reaching the body by the reserved prefix.
  def target
    @target ||= Class.new do
      attr_reader :calls

      def initialize = @calls = []

      private

      def __call(name, *args, **kwargs, &block)
        @calls << [name, args, kwargs]
        send(Candor.body_name(name), *args, **kwargs, &block)
      end
    end
  end

  def body_name(name = :greet) = Candor.body_name(name)

  # Bodies. `define_method` takes a Proc, a Method or an UnboundMethod, and nothing else.

  def test_a_block_body_runs_with_the_receiver_as_self
    Candor.define(target, :who) { self }
    instance = target.new

    assert_same instance, instance.who
  end

  def test_define_returns_the_canonical_name
    assert_equal :greet, Candor.define(target, :greet, aliases: [:hello]) { :hi }
  end

  def test_a_proc_body_with_required_positionals_compiles_to_a_strict_signature
    Candor.define(target, :add, body: proc { |a, b| a + b })

    assert_equal 2, target.instance_method(:add).arity
    assert_equal 3, target.new.add(1, 2)
    assert_raises(ArgumentError) { target.new.add(1) }
  end

  def test_a_method_body_is_accepted
    source = Class.new { def greet(name, greeting = "hi") = "#{greeting}, #{name}" }
    child = Class.new(source)
    Candor.define(child, :greet, body: source.new.method(:greet))

    assert_equal "hi, bob", child.new.greet("bob")
    assert_equal source.instance_method(:greet).source_location, child.instance_method(:greet).source_location
  end

  def test_an_unbound_method_body_is_accepted
    mixin = Module.new { def greet(name) = "hi, #{name}" }
    consumer = Class.new { include mixin }
    Candor.define(consumer, :greet, body: mixin.instance_method(:greet))

    assert_equal "hi, bob", consumer.new.greet("bob")
  end

  def test_a_call_object_body_is_refused
    callable = Object.new
    def callable.call(name) = name

    error = assert_raises(TypeError) { Candor.define(target, :greet, body: callable) }

    assert_match(/block, a Proc, a Method or an UnboundMethod with a source_location/, error.message)
    refute_includes target.instance_methods(false), :greet
  end

  def test_a_curried_proc_body_is_refused
    error = assert_raises(TypeError) { Candor.define(target, :greet, body: proc { |a, b| [a, b] }.curry) }

    assert_match(/source_location/, error.message)
  end

  def test_a_c_defined_method_body_is_refused
    error = assert_raises(TypeError) { Candor.define(target, :puts, body: method(:puts)) }

    assert_match(/curried procs, symbol-to-procs and C-defined methods have none/, error.message)
  end

  # A `#call` object is refused for its kind, so the advice the location-less bodies get would be a dead
  # end here: `define_method` never takes one, at any location.
  def test_a_call_object_body_is_refused_and_no_source_location_rescues_it
    callable = Object.new
    def callable.call(name) = name

    error = assert_raises(TypeError) do
      Candor.define(target, :greet, source_location: ["/nowhere.rb", 1], body: callable)
    end

    refute_match(/takes an explicit source_location/, error.message)
  end

  def test_a_missing_body_is_refused
    assert_raises(TypeError) { Candor.define(target, :greet) }
  end

  def test_a_non_module_target_is_refused
    assert_raises(TypeError) { Candor.define(Object.new, :greet) { :hi } }
  end

  # `define_method` would raise this itself — one step too late, with the prior wrapper already gone.
  def test_a_body_whose_owner_is_not_an_ancestor_is_refused_before_any_target_state_is_touched
    Candor.define(target, :greet) { :first }
    before = target.instance_methods(false) + target.private_instance_methods(false)

    assert_raises(TypeError) { Candor.define(target, :greet, body: String.instance_method(:upcase)) }

    assert_equal before, target.instance_methods(false) + target.private_instance_methods(false)
    assert_equal :first, target.new.greet
  end

  # Validation. Nothing below mutates the target.

  def test_a_frozen_target_gains_no_methods
    frozen = Class.new.freeze

    assert_raises(FrozenError) { Candor.define(frozen, :greet, aliases: %i[hello hi]) { :hi } }

    assert_empty frozen.instance_methods(false)
    assert_empty frozen.private_instance_methods(false)
  end

  def test_a_name_under_the_reserved_prefix_is_refused
    %i[greet hello].each do |canonical|
      assert_raises(ArgumentError) do
        Candor.define(target, canonical, aliases: [Candor.body_name(:x)]) { :hi }
      end
    end

    refute_includes target.instance_methods(false), :greet
  end

  def test_an_interceptor_name_that_is_not_a_callable_method_name_is_refused
    assert_raises(ArgumentError) { Candor.define(target, :greet, via: :"__call; puts 1") { :hi } }

    refute_includes target.instance_methods(false), :greet
  end

  # Without an interceptor the body's own name is the call site, so the canonical name has to be one.
  def test_a_canonical_name_that_cannot_be_called_is_refused_in_direct_forward_mode
    assert_raises(ArgumentError) { Candor.define(target, :"foo bar") { :hi } }
  end

  def test_a_canonical_name_that_cannot_be_called_survives_interceptor_mode
    Candor.define(target, :"foo bar", via: :__call) { :hi }

    assert_equal :hi, target.new.send(:"foo bar")
  end

  def test_a_malformed_parameter_override_is_refused_before_the_body_is_installed
    assert_raises(ArgumentError) { Candor.define(target, :greet, parameters: [[:wat]]) { :hi } }

    assert_empty target.private_instance_methods(false).grep(/\A#{Candor::BODY_PREFIX}/)
  end

  # `Signature.parameters!` reads one entry at a time, so a combination only Ruby's parser rejects reaches
  # `eval`. Compiling before the first mutation is what keeps a rejected re-fabrication from destroying the
  # method it was replacing.
  def test_a_parameter_override_only_the_parser_can_reject_leaves_a_prior_fabrication_intact
    Candor.define(target, :greet) { :first }
    before = target.instance_methods(false) + target.private_instance_methods(false)

    [[%i[rest a], %i[rest b]], [%i[key a], %i[key a]], [%i[block b], %i[req a]]].each do |shape|
      # A duplicate keyword warns as it parses; that is Ruby reading source written to be rejected.
      capture_io do
        assert_raises(ArgumentError, shape.inspect) do
          Candor.define(target, :greet, parameters: shape) { |*a, **k, &b| [a, k, b] }
        end
      end

      assert_equal :first, target.new.greet
      assert_equal before, target.instance_methods(false) + target.private_instance_methods(false)
    end
  end

  # Shape override (R9). The body is untouched; only what the wrapper advertises changes.

  def test_an_empty_parameter_override_rejects_every_argument
    Candor.define(target, :catalog, parameters: []) { |page = 1| page }

    assert_equal 0, target.instance_method(:catalog).arity
    assert_equal 1, target.new.catalog
    assert_raises(ArgumentError) { target.new.catalog(2) }
  end

  # Location override. A caller whose body is a proc it generated needs to point the wrapper at what the
  # user wrote instead, or the gem's one promise reads as a lie about the caller's own source.

  def test_a_source_location_override_is_what_every_name_reports
    location = ["/nowhere/initializer.rb", 42]
    Candor.define(target, :greet, aliases: [:hello], via: :__call, source_location: location) { |a| a }

    assert_equal location, target.instance_method(:greet).source_location
    assert_equal location, target.instance_method(:hello).source_location
    assert_equal :bob, target.new.greet(:bob)
  end

  # The override is the caller assuming responsibility for the honesty, so it also rescues the bodies
  # refused above — and only those the caller can honestly place.
  def test_a_source_location_override_fabricates_from_a_body_that_has_none
    Candor.define(target, :up, parameters: [%i[req a]], source_location: ["/nowhere.rb", 1], body: :upcase.to_proc)

    assert_equal "HI", target.new.up("hi")
  end

  # Without a shape override the shape is read from the *installed* body, so the compile that forges the
  # location runs after the first mutation. A location-less body has to survive that path too — it is the
  # one a consumer takes whenever it overrides the location but not the shape.
  def test_a_source_location_override_fabricates_from_a_body_that_has_none_without_a_shape_override
    Candor.define(target, :up, source_location: ["/nowhere.rb", 1], body: :upcase.to_proc)

    assert_equal ["/nowhere.rb", 1], target.instance_method(:up).source_location
    assert_equal "HI", target.new.up("hi")
  end

  # `eval` refuses a line outside a C `int`, and it would refuse it from inside the compile above — with
  # the body already installed. So the range is part of the shape, not a detail of the renderer.
  def test_a_malformed_source_location_is_refused_before_the_body_is_installed
    malformed = ["nowhere.rb", ["nowhere.rb"], ["nowhere.rb", "1"], [1, "nowhere.rb"], [],
                 ["nowhere.rb", 1, 2], ["nowhere.rb", 2**31], ["nowhere.rb", -(2**31) - 1]]

    malformed.each do |location|
      error = assert_raises(ArgumentError, location.inspect) do
        Candor.define(target, :greet, source_location: location) { :hi }
      end

      assert_match(/malformed source_location/, error.message)
    end
    assert_empty target.private_instance_methods(false).grep(/\A#{Candor::BODY_PREFIX}/)
  end

  # Visibility and naming.

  def test_the_wrapper_is_public_and_the_body_is_private_under_the_reserved_prefix
    Candor.define(target, :greet) { :hi }

    assert_includes target.public_instance_methods(false), :greet
    assert_includes target.private_instance_methods(false), body_name
    assert_equal [body_name], target.private_instance_methods(false).grep(/\A#{Candor::BODY_PREFIX}/)
  end

  # Multiple names.

  def test_every_name_shares_one_dispatch_and_the_interceptor_sees_the_canonical_name
    Candor.define(target, :greet, aliases: %i[hello hi], via: :__call) { |name, greeting: "hi"| [greeting, name] }
    instance = target.new

    assert_equal %w[hi bob], instance.hello("bob")
    assert_equal %w[yo ann], instance.hi("ann", greeting: "yo")
    assert_equal [[:greet, ["bob"], {}], [:greet, ["ann"], { greeting: "yo" }]], instance.calls
    canonical = target.instance_method(:greet)
    %i[hello hi].each do |name|
      assert_equal canonical.parameters, target.instance_method(name).parameters
      assert_equal canonical.source_location, target.instance_method(name).source_location
    end
  end

  # Re-fabrication (R15).

  def test_re_fabricating_a_name_emits_no_warning_and_leaves_one_body_behind
    emitted = warnings do
      Candor.define(target, :greet) { :first }
      Candor.define(target, :greet) { :second }
    end

    assert_empty emitted
    assert_equal :second, target.new.greet
    assert_equal :second, target.new.send(body_name)
    assert_equal [body_name], target.private_instance_methods(false).grep(/\A#{Candor::BODY_PREFIX}/)
  end

  # Last-write-wins, documented: an alias from a prior fabrication is not tracked, so it keeps its own
  # dispatch — its original signature — while rebinding to the replacement body.
  def test_a_prior_alias_stays_installed_and_rebinds_to_the_replacement_body
    Candor.define(target, :greet, aliases: [:hello]) { |name, greeting = "yo"| [greeting, name] }
    Candor.define(target, :greet) { |name| [:new, name] }
    instance = target.new

    assert_equal [:new, "bob"], instance.greet("bob")
    assert_equal [:new, "bob"], instance.hello("bob")
    assert_equal(-2, target.instance_method(:hello).arity)
    assert_equal 1, target.instance_method(:greet).arity
    # The stale signature accepts an argument the replacement body cannot.
    assert_raises(ArgumentError) { instance.hello("bob", "hi") }
  end

  def test_replacing_a_hand_written_method_is_warning_free
    handwritten = Class.new { def greet = :hand }

    assert_empty(warnings { Candor.define(handwritten, :greet) { :fabricated } })
    assert_equal :fabricated, handwritten.new.greet
  end

  def test_an_inherited_method_is_shadowed_not_removed
    parent = Class.new { def greet = :parent }
    child = Class.new(parent)

    assert_empty(warnings { Candor.define(child, :greet) { :child } })
    assert_equal :child, child.new.greet
    assert_equal :parent, parent.new.greet
  end

  # Interceptor mode, end to end.

  def test_a_wrong_arity_call_never_reaches_the_interceptor
    rescuer = interceptor_that_rescues_everything
    Candor.define(rescuer, :greet, via: :__call) { |name, greeting = "hi"| "#{greeting}, #{name}" }
    instance = rescuer.new

    error = assert_raises(ArgumentError) { instance.greet }

    assert_equal "wrong number of arguments (given 0, expected 1..2)", error.message
    assert_nil instance.ran
  end

  def test_an_unknown_keyword_never_reaches_the_interceptor
    rescuer = interceptor_that_rescues_everything
    Candor.define(rescuer, :greet, via: :__call) { |name, greeting: "hi"| "#{greeting}, #{name}" }

    error = assert_raises(ArgumentError) { rescuer.new.greet("bob", grating: "yo") }

    assert_equal "unknown keyword: :grating", error.message
  end

  def test_an_unpassed_optional_is_dropped_from_what_the_interceptor_receives
    Candor.define(target, :greet, via: :__call) { |name, greeting = "hi"| "#{greeting}, #{name}" }
    instance = target.new

    assert_equal "hi, bob", instance.greet("bob")
    assert_equal [[:greet, ["bob"], {}]], instance.calls
  end

  # The memoizing shape: an interceptor that answers without ever running the body.
  def test_an_interceptor_may_decline_to_run_the_body
    memoizer = Class.new do
      private

      def __call(_name, *) = :cached
    end
    Candor.define(memoizer, :catalog, parameters: [], via: :__call) { raise "the body ran" }

    assert_equal :cached, memoizer.new.catalog
  end

  # Direct-forward mode, end to end.

  def test_without_an_interceptor_the_wrapper_returns_what_the_body_returns
    Candor.define(target, :greet) { |name, greeting = "hi", punct: "!"| "#{greeting}, #{name}#{punct}" }
    instance = target.new

    assert_equal "hi, bob!", instance.greet("bob")
    assert_equal "yo, bob?", instance.greet("bob", "yo", punct: "?")
    assert_empty instance.calls
  end

  # Dispatch shapes installed through `Candor.define`: every optional combination, flag shadowing,
  # reserved-word method names, non-identifier aliases, and visibility on classes with `private`.

  def test_trailing_optional_positionals_distinguish_omitted_from_passed_values
    Candor.define(target, :tri) { |a, b = :db, c = :dc| [a, b, c] }
    instance = target.new

    assert_equal [1, :db, :dc], instance.tri(1)
    assert_equal [1, nil, :dc], instance.tri(1, nil)
    assert_equal [1, true, false], instance.tri(1, true, false)
  end

  def test_optional_positional_followed_by_other_parameters_forwards_every_kind
    Candor.define(target, :post_req) { |a = :da, b| [a, b] }
    Candor.define(target, :with_rest) { |a, b = :db, *r, &blk| [a, b, r, blk&.call] }
    Candor.define(target, :with_nokey, body: self.class.shape("proc { |a, b = :db, **nil| [a, b] }"))
    instance = target.new

    assert_equal [:da, 9], instance.post_req(9)
    assert_equal [true, 9], instance.post_req(true, 9)
    assert_equal [1, :db, [], :ran], instance.with_rest(1) { :ran }
    assert_equal [1, nil, [2, 3], :ran], instance.with_rest(1, nil, 2, 3) { :ran }
    assert_equal [1, :db], instance.with_nokey(1)
    assert_equal [1, 2], instance.with_nokey(1, 2)
    assert_raises(ArgumentError) { instance.with_nokey(1, k: 2) }
  end

  def test_optional_keywords_dispatch_across_branch_and_hash_modes
    Candor.define(target, :two_kw) { |j: :dj, k: :dk| [j, k] }
    Candor.define(target, :kw_then_req, body: self.class.shape("proc { |k0: :d0, k1:| [k0, k1] }"))
    Candor.define(target, :kw_and_rest) { |k: :dk, **kw| [k, kw] }
    Candor.define(target, :kw_and_blk) { |k: :dk, &blk| [k, blk&.call] }
    Candor.define(target, :mixed) do |a, b = 1, *r, k:, c: 2, d: 3, e: 4, **kw, &blk|
      [a, b, r, k, c, d, e, kw, blk&.call]
    end
    instance = target.new

    assert_equal %i[dj dk], instance.two_kw
    assert_equal [nil, true], instance.two_kw(j: nil, k: true)
    assert_equal [:dj, false], instance.two_kw(k: false)
    assert_equal [true, :dk], instance.two_kw(j: true)
    assert_equal [:d0, 9], instance.kw_then_req(k1: 9)
    assert_equal [nil, 9], instance.kw_then_req(k0: nil, k1: 9)
    assert_equal [:dk, { z: 1 }], instance.kw_and_rest(z: 1)
    assert_equal [nil, { z: 1 }], instance.kw_and_rest(k: nil, z: 1)
    assert_equal(%i[dk ran], instance.kw_and_blk { :ran })
    assert_equal([true, :ran], instance.kw_and_blk(k: true) { :ran })
    assert_equal [1, 1, [], :req, 2, 3, 4, {}, nil], instance.mixed(1, k: :req)
    assert_equal [1, 9, [8], :req, nil, true, false, { z: 1 }, :ran],
                 instance.mixed(1, 9, 8, k: :req, c: nil, d: true, e: false, z: 1) { :ran }
  end

  def test_keywords_named_like_generated_flags_cannot_shadow_optional_detection
    Candor.define(target, :flags, body: self.class.shape("proc { |__u0: 1, __u1: 2| [__u0, __u1] }"))
    instance = target.new

    assert_equal [1, 2], instance.flags
    assert_equal [nil, true], instance.flags(__u0: nil, __u1: true)
  end

  def test_reserved_word_canonical_names_and_non_identifier_aliases_install_cleanly
    Candor.define(target, :end) { |a = :da| a }
    Candor.define(target, :class, via: :__call) { |a| a }
    Candor.define(target, :greet, aliases: [:"foo bar"], via: :__call) { |a = :da| a }
    instance = target.new

    assert_equal :da, instance.send(:end)
    assert_equal 5, instance.send(:end, 5)
    assert_equal 7, instance.send(:class, 7)
    assert_equal :da, instance.send(:"foo bar")
    assert_equal 9, instance.send(:"foo bar", 9)
  end

  def test_a_wrapper_installed_onto_a_class_with_private_visibility_is_still_public
    klass = Class.new do
      private

      Candor.define(self, :greet, aliases: [:hi]) { :ok }

      def helper = :h
    end

    assert_includes klass.public_instance_methods(false), :greet
    assert_includes klass.public_instance_methods(false), :hi
    assert_equal :ok, klass.new.greet
    assert_equal :ok, klass.new.hi
  end

  def test_non_identifier_canonical_with_invalid_parameter_combination_leaves_target_intact
    Candor.define(target, :"foo bar", via: :__call) { :first }
    before = target.instance_methods(false) + target.private_instance_methods(false)

    assert_raises(ArgumentError) do
      Candor.define(target, :"foo bar", via: :__call, parameters: [%i[rest a], %i[rest b]]) { :second }
    end

    assert_equal :first, target.new.send(:"foo bar")
    assert_equal before, target.instance_methods(false) + target.private_instance_methods(false)
  end

  private

  def interceptor_that_rescues_everything
    Class.new do
      attr_reader :ran

      private

      def __call(name, ...)
        @ran = true
        send(Candor.body_name(name), ...)
      rescue StandardError
        :rescued
      end
    end
  end
end
