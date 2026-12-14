require "../../spec_helper"

private HIERARCHY = <<-CRYSTAL
  abstract class Foo
    abstract def foo
  end

  class Bar < Foo
    def foo
      x = 1
      x &+ 1
    end
  end

  class Baz < Foo
    def foo
      x = 2
      x &+ 2
    end
  end

  class Holder
    def initialize(@foo : Foo)
    end

    def foo
      @foo
    end
  end
  CRYSTAL

private def generated_functions(code, flags = nil)
  result = semantic(code, inject_primitives: true, flags: flags)
  mod = result.program.codegen(result.node, single_module: true)[""].mod
  names = [] of String
  mod.functions.each { |func| names << func.name }
  names
end

private def generates?(code, method, flags = nil)
  generated_functions(code, flags).any?(&.includes?(method))
end

describe "Code gen: dispatch of types that are never instantiated" do
  it "doesn't generate methods of a subclass that is never instantiated" do
    code = <<-CRYSTAL
      #{HIERARCHY}
      Holder.new(Bar.new).foo.foo
      CRYSTAL

    generates?(code, "Bar#foo").should be_true
    generates?(code, "Baz#foo").should be_false
    run(code).to_i.should eq(2)
  end

  it "generates them with -Dwithout_dispatch_dce" do
    code = <<-CRYSTAL
      #{HIERARCHY}
      Holder.new(Bar.new).foo.foo
      CRYSTAL

    generates?(code, "Baz#foo", flags: "without_dispatch_dce").should be_true
  end

  it "generates methods of every instantiated subclass" do
    code = <<-CRYSTAL
      #{HIERARCHY}
      Holder.new(Bar.new).foo.foo &+ Holder.new(Baz.new).foo.foo
      CRYSTAL

    generates?(code, "Bar#foo").should be_true
    generates?(code, "Baz#foo").should be_true
    run(code).to_i.should eq(6)
  end

  it "considers a subclass instantiated even if that happens after the dispatch" do
    run(<<-CRYSTAL).to_i.should eq(4)
      #{HIERARCHY}

      def call(holder)
        holder.foo.foo
      end

      call(Holder.new(Bar.new))
      call(Holder.new(Baz.new))
      CRYSTAL
  end

  it "considers subclasses instantiated through a virtual metaclass" do
    code = <<-CRYSTAL
      class Foo
        def foo
          x = 1
          x &+ 1
        end
      end

      class Bar < Foo
        def foo
          x = 2
          x &+ 2
        end
      end

      class Holder
        def initialize(@foo : Foo)
        end

        def foo
          @foo
        end
      end

      klass = 1 == 2 ? Foo : Bar
      Holder.new(klass.new).foo.foo
      CRYSTAL

    generates?(code, "Foo#foo").should be_true
    generates?(code, "Bar#foo").should be_true
    run(code).to_i.should eq(4)
  end

  it "dispatches on an instance that went through a pointer cast" do
    code = <<-CRYSTAL
      #{HIERARCHY}

      Bar.new
      Baz.new.as(Void*).as(Foo).foo
      CRYSTAL

    generates?(code, "Baz#foo").should be_true
    run(code).to_i.should eq(4)
  end

  it "doesn't consider a class instantiated because a pointer is cast to its superclass" do
    code = <<-CRYSTAL
      #{HIERARCHY}

      Bar.new.as(Void*).as(Foo).foo
      CRYSTAL

    generates?(code, "Baz#foo").should be_false
    run(code).to_i.should eq(2)
  end

  it "considers a class instantiated when a pointer is cast to it" do
    code = <<-CRYSTAL
      class Baz
        def foo
          x = 2
          x &+ 2
        end
      end

      struct Nil
        def foo
          0
        end
      end

      class Holder
        def initialize(@foo : Baz?)
        end

        def foo
          @foo
        end
      end

      memory = Pointer(Int32).malloc(4_u64)
      Holder.new(memory.as(Baz)).foo.foo
      CRYSTAL

    generates?(code, "Baz#foo").should be_true
    run(code).to_i.should eq(4)
  end

  it "considers a class instantiated when its type id is used" do
    code = <<-CRYSTAL
      #{HIERARCHY}

      memory = Pointer(Int32).malloc(4_u64)
      memory.value = Baz.crystal_instance_type_id
      Bar.new
      memory.as(Foo).foo
      CRYSTAL

    generates?(code, "Baz#foo").should be_true
    run(code).to_i.should eq(4)
  end

  it "considers a class instantiated when pre-initialized" do
    code = <<-CRYSTAL
      #{HIERARCHY}

      memory = Pointer(Int32).malloc(4_u64)
      Bar.new
      baz = Baz.pre_initialize(memory)
      Holder.new(baz).foo.foo
      CRYSTAL

    generates?(code, "Baz#foo").should be_true
    run(code).to_i.should eq(4)
  end

  it "prunes dispatch on a union type" do
    code = <<-CRYSTAL
      class Bar
        def foo
          x = 1
          x &+ 1
        end
      end

      class Baz
        def foo
          x = 2
          x &+ 2
        end
      end

      class Holder
        def initialize(@foo : Bar | Baz | Int32)
        end

        def foo
          @foo
        end
      end

      struct Int32
        def foo
          self
        end
      end

      Holder.new(Bar.new).foo.foo &+ Holder.new(10).foo.foo
      CRYSTAL

    generates?(code, "Bar#foo").should be_true
    generates?(code, "Baz#foo").should be_false
    run(code).to_i.should eq(12)
  end

  it "prunes dispatch on a module type" do
    code = <<-CRYSTAL
      module Moo
      end

      class Bar
        include Moo

        def foo
          x = 1
          x &+ 1
        end
      end

      class Baz
        include Moo

        def foo
          x = 2
          x &+ 2
        end
      end

      class Holder
        def initialize(@foo : Moo)
        end

        def foo
          @foo
        end
      end

      Holder.new(Baz.new).foo.foo
      CRYSTAL

    generates?(code, "Bar#foo").should be_false
    generates?(code, "Baz#foo").should be_true
    run(code).to_i.should eq(4)
  end

  it "prunes multidispatch on an argument" do
    code = <<-CRYSTAL
      #{HIERARCHY}

      def bar(x : Bar)
        y = 1
        y &+ 1
      end

      def bar(x : Baz)
        y = 2
        y &+ 2
      end

      bar(Holder.new(Bar.new).foo)
      CRYSTAL

    functions = generated_functions(code)
    functions.any?(&.includes?("bar<Bar>")).should be_true
    functions.any?(&.includes?("bar<Baz>")).should be_false
    run(code).to_i.should eq(2)
  end

  it "doesn't prune struct hierarchies" do
    code = <<-CRYSTAL
      abstract struct Foo
      end

      struct Bar < Foo
        def foo
          x = 1
          x &+ 1
        end
      end

      struct Baz < Foo
        def foo
          x = 2
          x &+ 2
        end
      end

      class Holder
        def initialize(@foo : Foo)
        end

        def foo
          @foo
        end
      end

      baz = uninitialized Baz
      Holder.new(Bar.new)
      Holder.new(baz).foo.foo
      CRYSTAL

    generates?(code, "Baz#foo").should be_true
    run(code).to_i.should eq(4)
  end

  it "generates a dispatch where no branch is left" do
    code = <<-CRYSTAL
      #{HIERARCHY}

      class Optional
        def initialize(@foo : Foo?)
        end

        def foo
          @foo
        end
      end

      if foo = Optional.new(nil).foo
        foo.foo
      else
        10
      end
      CRYSTAL

    generates?(code, "Bar#foo").should be_false
    generates?(code, "Baz#foo").should be_false
    run(code).to_i.should eq(10)
  end

  it "prunes dispatch with the prelude" do
    run(<<-CRYSTAL).to_string.should eq("Bar,Baz")
      require "prelude"

      abstract class Foo
        abstract def name : String
      end

      class Bar < Foo
        def name : String
          "Bar"
        end
      end

      class Baz < Foo
        def name : String
          "Baz"
        end
      end

      class Qux < Foo
        def name : String
          "Qux"
        end
      end

      [Bar, Baz].map(&.new.as(Foo)).join(",", &.name)
      CRYSTAL
  end
end
