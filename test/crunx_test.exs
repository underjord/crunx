defmodule CrunxTest do
  use ExUnit.Case
  doctest Crunx

  test "greets the world" do
    assert Crunx.hello() == :world
  end
end
