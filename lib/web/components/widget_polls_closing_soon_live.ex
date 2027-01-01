defmodule Bonfire.Poll.Web.WidgetPollsClosingSoonLive do
  @moduledoc """
  Dashboard widget showing open polls ordered by closing time (soonest
  first), in the shared carousel (`Bonfire.UI.Common.CarouselLive`), as the
  "Spotlight" and "Who to follow" widgets are. Each poll renders as the full
  standard poll preview (`Bonfire.Poll.Web.Preview.QuestionLive`) — the same
  component feeds use — so the status band, options, tallies and inline voting
  all match the rest of the app. The default limit is 3; pass `limit={N}` to
  override.

  Renders nothing when there are no qualifying polls — the surrounding page lays
  out cleanly without a stub.
  """
  use Bonfire.UI.Common.Web, :stateless_component

  declare_widget(l("Polls closing soon"),
    id: :polls_closing_soon,
    current_user_required: true,
    props: [limit: 3, widget_title: l("Polls closing soon")],
    skeleton: :poll,
    description: l("Votes still open"),
    empty_note: l("Shows once there is a poll")
  )

  alias Bonfire.Poll.Questions
  alias Bonfire.Poll.Votes
  alias Bonfire.Poll.Web.Preview.QuestionLive

  prop limit, :integer, default: 3
  prop widget_title, :string, default: nil

  @doc """
  Returns `%{polls: [...], vote_state: ...}` — the poll rows plus an empty vote
  state, so `QuestionLive` shows no results and runs no vote query.

  The poll list is cached once per circle (guests, or everyone signed in) for 1
  hour, and no query runs per viewer. At render time it drops the polls that have
  ended (from the cached voting dates) and the ones the viewer voted on (from the
  per-user cache of voted ids that `Votes.vote/4` writes; a miss counts as none voted).
  """
  def load(current_user, limit) do
    # a failed load shows no polls, instead of taking the page down
    %{polls: polls} =
      Questions.closing_soon_widget(current_user, limit, guard: true, fallback: %{polls: []})

    voted_ids = Votes.cached_voted_question_ids(current_user)

    polls =
      Enum.reject(polls, fn poll ->
        Questions.voting_ended?(poll) or MapSet.member?(voted_ids, id(poll))
      end)

    # empty on purpose: the widget shows no results, so no vote query runs per viewer
    %{polls: polls, vote_state: Votes.empty_preview_vote_state()}
  end

  @doc "Busts the closing-soon cache for the current viewer (recomputed lazily on next read)."
  def handle_event("reset_polls_closing_soon", params, socket) do
    Questions.closing_soon_widget(current_user(socket), reset_limit(params), cache: :reset)

    {:noreply,
     assign_flash(
       socket,
       :info,
       # l("Polls have been reset.") <> " " <> l("You need to reload to see updates, if any.")
       l(
         "The list of polls will update when you reload the page, and for everyone else on their next page load."
       )
     )}
  end

  defp reset_limit(%{"limit" => limit}) when is_binary(limit), do: String.to_integer(limit)
  defp reset_limit(_), do: 3

  @doc "Stable DOM id for a poll card — the anchor shared by the preview hook and its trigger."
  def poll_card_id(poll),
    do: deterministic_dom_id(__MODULE__, id(poll) || "no-id", "poll_preview")

  @doc "Title for the preview modal — the poll question, else a generic label."
  def poll_title(poll),
    do: e(QuestionLive.post_content(poll), :name, nil) || l("Poll")

  @doc "The poll's author, from the `created` assoc proloaded by `Questions.list_closing_soon/2`."
  def poll_creator(poll), do: e(poll, :created, :creator, nil)

  @doc "Display name for the byline, falling back to the username."
  def creator_name(creator),
    do: e(creator, :profile, :name, nil) || e(creator, :character, :username, nil)

  @doc "Avatar URL for the byline (generated fallback is handled by `AvatarLive`)."
  def creator_avatar(creator), do: Bonfire.Common.Media.avatar_url(creator)

  @doc "Profile path for the byline. Never `nil` — `LinkLive` requires a `to`."
  def creator_path(creator), do: path(creator, [], preload_if_needed: false) || "#"
end
