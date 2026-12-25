defmodule Swoosh do
  @external_resource "README.md"
  @moduledoc File.read!("README.md")
             |> String.replace("# Swoosh\n\n", "", global: false)
             |> String.replace("(#adapters", "(#module-adapters")

  @version "1.31.1"

  @doc false
  def version, do: @version

  @doc false
  def json_library, do: Jason
end
