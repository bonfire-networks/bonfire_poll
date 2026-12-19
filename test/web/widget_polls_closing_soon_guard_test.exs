defmodule Bonfire.Poll.Web.WidgetPollsClosingSoonGuardTest do
  # widgets render inside the page's process, so a load that failed (eg. a query that timed out) gives a value the template renders as "nothing", not a crash. The cache keeps the failure for a few minutes (see `Bonfire.Common.CacheTest`, "with guard: true"); this checks what the loader gives meanwhile
  use ExUnit.Case, async: false

  alias Bonfire.Common.Cache
  alias Bonfire.Poll.Questions
  alias Bonfire.Poll.Web.WidgetPollsClosingSoonLive

  # a limit no widget uses, so the key is this test's own
  @limit 7

  test "while a failed load is kept in the cache, there are no polls to show" do
    viewer = %{id: "01KGH756NGX58MX0M24G110TVM"}
    key = Questions.closing_soon_cache_key(viewer, @limit)
    on_exit(fn -> Cache.remove(key) end)
    Cache.put(key, {:error, %RuntimeError{message: "the query timed out"}}, async: false)

    assert %{polls: []} = WidgetPollsClosingSoonLive.load(viewer, @limit)
  end
end
