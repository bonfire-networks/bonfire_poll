defmodule Bonfire.Poll.Web.WidgetPollsClosingSoonTest do
  @moduledoc "The \"Polls closing soon\" widget is the shared carousel (`Bonfire.UI.Common.CarouselLive`), as the other dashboard widgets are."
  use Bonfire.Poll.ConnCase, async: false
  use Bonfire.Common.E
  import PhoenixTest

  alias Bonfire.Poll.Web.WidgetPollsClosingSoonLive

  # `render_stateless/3` doesn't hand `__context__` to a Surface component, so the widget couldn't see the user
  defp render_widget(user) do
    assigns =
      WidgetPollsClosingSoonLive
      |> Surface.default_props()
      |> Map.new()
      |> Map.put(:__context__, %{current_user: user})

    Phoenix.LiveViewTest.render_component(&WidgetPollsClosingSoonLive.render/1, assigns)
  end

  test "shows open polls as cards, with arrows and a dot each" do
    user = fake_user!()
    now = DateTime.utc_now()

    for hours <- 1..2 do
      {:ok, _} =
        fake_question(
          %{
            post_content: %{name: "Closing in #{hours}h"},
            voting_dates: [
              DateTime.add(now, -60, :second),
              DateTime.add(now, hours * 3600, :second)
            ]
          },
          current_user: user,
          boundary: "public"
        )
    end

    Bonfire.Poll.Questions.closing_soon_widget(user, 3, cache: :reset)

    doc = render_widget(user) |> Floki.parse_document!()

    assert length(
             Floki.find(
               doc,
               "#polls-closing-soon-carousel [data-carousel-card] [data-role=poll_card]"
             )
           ) == 2

    assert Floki.attribute(doc, "[data-role=carousel_dots]", "data-carousel-dots") ==
             ["polls-closing-soon-carousel"]

    assert Floki.attribute(doc, "button[data-carousel-scroll]", "aria-controls") |> Enum.uniq() ==
             ["polls-closing-soon-carousel"]
  end

  test "rendering the cards looks up no creator avatar, which the list already has" do
    author = fake_user!()
    icon_url = "https://example.com/avatar.png"

    {:ok, media} =
      Bonfire.Files.Media.insert(author, icon_url, %{media_type: "image/png", size: 0}, %{
        url: icon_url
      })

    {:ok, author} = Bonfire.Me.Profiles.set_profile_image(:icon, author, media)

    viewer = fake_user!()
    open_poll!(author, "First poll by someone with an avatar")
    open_poll!(author, "Second poll by someone with an avatar")
    reset_cache(viewer)
    on_exit(fn -> reset_cache(nil) end)

    {html, media_queries} =
      count_queries("bonfire_files_media", fn -> render_widget(viewer) end)

    assert media_queries == 0

    assert html
           |> Floki.parse_document!()
           |> Floki.attribute("[data-role=poll_author] img", "src") == [icon_url, icon_url]
  end

  # how many queries on `source` this process makes while running `fun`
  defp count_queries(source, fun) do
    test_process = self()
    handler = make_ref()
    counter = :counters.new(1, [])

    :telemetry.attach(
      handler,
      Bonfire.Common.Config.repo().config()[:telemetry_prefix] ++ [:query],
      fn _, _, meta, _ ->
        if self() == test_process and meta[:source] == source, do: :counters.add(counter, 1, 1)
      end,
      nil
    )

    result = fun.()
    :telemetry.detach(handler)

    {result, :counters.get(counter, 1)}
  end

  defp open_poll!(user, name, opts \\ []) do
    now = DateTime.utc_now()

    {:ok, poll} =
      fake_question_with_choices(
        %{
          post_content: %{name: name},
          voting_dates: [DateTime.add(now, -60, :second), DateTime.add(now, 3600, :second)]
        },
        [%{name: "Alpha"}, %{name: "Beta"}],
        [current_user: user, boundary: "public"] ++ opts
      )

    poll
  end

  defp reset_cache(user) do
    Bonfire.Poll.Questions.closing_soon_widget(user, 3, cache: :reset)
  end

  defp card_names(doc),
    do: doc |> Floki.find("[data-role=poll_card]") |> Enum.map(&Floki.text/1)

  # opens the dashboard card's preview, pushing the event the client hook pushes on a click
  defp open_from_dashboard(conn, poll) do
    conn
    |> visit("/dashboard")
    |> wait_async()
    |> assert_has("[data-role=poll_card]")
    |> unwrap(fn view ->
      view
      |> with_target("[data-role=poll_card] [id*='open_preview']")
      |> render_hook("open", %{})

      # content arrives as messages handled after the event
      render(view)
    end)
    # positive first: the preview shows this poll
    |> assert_has("#preview_content", text: e(poll, :post_content, :name, nil))
  end

  defp poll_page(poll),
    do: poll |> Bonfire.UI.Common.PreviewCardLive.card_permalink() |> String.trim_trailing("#")

  test "a poll opened from the dashboard shows its author's avatar, as on its own page" do
    account = fake_account!()
    viewer = fake_user!(account)
    author = fake_user!()
    reset_cache(viewer)
    on_exit(fn -> reset_cache(nil) end)

    poll = open_poll!(author, "Dashboard preview poll")
    reset_cache(viewer)
    conn = conn(user: viewer, account: account)

    # control: the poll's own page shows it
    conn
    |> visit(poll_page(poll))
    |> wait_async()
    |> assert_has("[data-id=subject_avatar][data-subject-id='#{author.id}']")

    conn
    |> open_from_dashboard(poll)
    |> assert_has("#preview_content [data-id=subject_avatar][data-subject-id='#{author.id}']")
    |> refute_has("#preview_content [data-role=view_remotely]")
  end

  test "a remote poll opened from the dashboard offers to view it remotely, as on its own page" do
    icon_url = "https://mocked.local/media/poll-author.png"

    Tesla.Mock.mock(fn %{method: :get, url: url} ->
      actor = Bonfire.Federate.ActivityPub.Simulate.actor_json(url)
      Tesla.Mock.json(put_in(actor, ["icon", "url"], icon_url))
    end)

    account = fake_account!()
    viewer = fake_user!(account)
    author = Bonfire.Social.Fake.fake_remote_user!()
    reset_cache(viewer)
    on_exit(fn -> reset_cache(nil) end)

    poll = open_poll!(author, "Remote dashboard poll")
    uri = "https://mocked.local/objects/#{poll.id}"
    {:ok, _} = Bonfire.Federate.ActivityPub.Peered.save_canonical_uri(poll, uri)
    reset_cache(viewer)
    conn = conn(user: viewer, account: account)

    remotely = "[data-role=view_remotely] a[href='#{uri}']"

    # control: the poll's own page offers it
    conn
    |> visit(poll_page(poll))
    |> wait_async()
    |> assert_has(remotely)

    conn
    |> open_from_dashboard(poll)
    |> assert_has("#preview_content #{remotely}")
    |> assert_has(
      "#preview_content [data-id=subject_avatar][data-subject-id='#{author.id}'] img[src='#{icon_url}']"
    )
  end

  test "a poll preview keeps the author's avatar and \"View remotely\" after it updates" do
    Tesla.Mock.mock(fn %{url: url} ->
      Tesla.Mock.json(Bonfire.Federate.ActivityPub.Simulate.actor_json(url))
    end)

    account = fake_account!()
    viewer = fake_user!(account)
    author = Bonfire.Social.Fake.fake_remote_user!()
    reset_cache(viewer)
    on_exit(fn -> reset_cache(nil) end)

    poll = open_poll!(author, "Updated remote poll")
    uri = "https://mocked.local/objects/#{poll.id}"
    {:ok, _} = Bonfire.Federate.ActivityPub.Peered.save_canonical_uri(poll, uri)
    reset_cache(viewer)

    # as the widget hands it over, with nothing loaded for the preview
    %{polls: [listed]} = Bonfire.Poll.Questions.closing_soon_widget(viewer, 3)

    avatar = "#preview_content [data-id=subject_avatar][data-subject-id='#{author.id}']"
    remotely = "#preview_content [data-role=view_remotely] a[href='#{uri}']"

    conn(user: viewer, account: account)
    |> open_from_dashboard(poll)
    |> assert_has(avatar)
    |> assert_has(remotely)
    # a vote in the preview
    |> within("#preview_content", fn session ->
      session
      |> choose("Alpha")
      |> submit()
    end)
    |> assert_has(avatar)
    |> assert_has(remotely)
    # what the modal does when it renders again: hand the thread the same object once more
    |> unwrap(fn view ->
      Phoenix.LiveView.send_update(view.pid, Bonfire.UI.Social.ObjectThreadLive,
        id: "preview_component",
        object_id: poll.id,
        object: listed,
        activity: nil
      )

      render(view)
    end)
    |> assert_has(avatar)
    |> assert_has(remotely)
  end

  test "shows no results or tallies, even after someone voted" do
    author = fake_user!()
    voter = fake_user!()
    viewer = fake_user!()
    reset_cache(viewer)
    on_exit(fn -> reset_cache(nil) end)

    poll = open_poll!(author, "Poll without results")
    [choice | _] = poll.choices

    assert {:ok, _} =
             Bonfire.Poll.Votes.vote(voter, poll, [%{choice_id: choice.id, weight: 1}])

    reset_cache(viewer)

    doc = render_widget(viewer) |> Floki.parse_document!()

    assert [_] = Floki.find(doc, "[data-role=poll_card]")
    assert Floki.find(doc, "[data-role=results-toggle]") == []
    assert Floki.find(doc, "[data-role=vote-count]") == []
  end

  test "does not render a poll that has ended since it was cached" do
    author = fake_user!()
    viewer = fake_user!()
    reset_cache(viewer)
    on_exit(fn -> reset_cache(nil) end)

    ended = open_poll!(author, "Already ended poll")
    open_poll!(author, "Open poll one")
    open_poll!(author, "Open poll two")

    reset_cache(viewer)
    %{polls: polls} = Bonfire.Poll.Questions.closing_soon_widget(viewer, 3)
    # the open polls are listed too (positive first)
    assert length(polls) == 3

    now = DateTime.utc_now()

    polls =
      Enum.map(polls, fn poll ->
        if poll.id == ended.id,
          do: %{
            poll
            | voting_dates: [DateTime.add(now, -7200, :second), DateTime.add(now, -60, :second)]
          },
          else: poll
      end)

    # as if it ended while sitting in the cache
    Bonfire.Common.Cache.put(
      Bonfire.Poll.Questions.closing_soon_cache_key(viewer, 3),
      %{polls: polls}
    )

    names = render_widget(viewer) |> Floki.parse_document!() |> card_names() |> Enum.join(" ")

    assert names =~ "Open poll one"
    assert names =~ "Open poll two"
    refute names =~ "Already ended poll"
  end

  test "drops a poll I voted on, for me only" do
    author = fake_user!()
    voter = fake_user!()
    other = fake_user!()
    reset_cache(voter)
    on_exit(fn -> reset_cache(nil) end)

    poll = open_poll!(author, "Poll I vote on")
    [choice | _] = poll.choices
    reset_cache(voter)

    assert render_widget(voter) |> Floki.parse_document!() |> card_names() |> Enum.join(" ") =~
             "Poll I vote on"

    assert {:ok, _} = Bonfire.Poll.Votes.vote(voter, poll, [%{choice_id: choice.id, weight: 1}])

    refute render_widget(voter) |> Floki.parse_document!() |> card_names() |> Enum.join(" ") =~
             "Poll I vote on"

    assert render_widget(other) |> Floki.parse_document!() |> card_names() |> Enum.join(" ") =~
             "Poll I vote on"
  end

  test "the reset toast says the list updates on reload" do
    me = fake_user!()

    socket = %Phoenix.LiveView.Socket{
      assigns: %{__changed__: %{}, flash: %{}, current_user: me}
    }

    assert {:noreply, socket} =
             WidgetPollsClosingSoonLive.handle_event("reset_polls_closing_soon", %{}, socket)

    assert Phoenix.Flash.get(socket.assigns.flash, :info) ==
             "The list of polls will update when you reload the page, and for everyone else on their next page load."
  end
end
