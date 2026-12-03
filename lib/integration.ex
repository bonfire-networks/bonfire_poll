defmodule Bonfire.Poll do
  @moduledoc "./README.md" |> File.stream!() |> Enum.drop(1) |> Enum.join()

  use Bonfire.Common.Config

  def repo, do: Config.repo()
end
