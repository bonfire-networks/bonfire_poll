defmodule Bonfire.Poll.Votes do
  use Bonfire.Common.Utils
  use Bonfire.Common.Repo
  use Arrows
  import ActivityPub.Config, only: [is_in: 2]
  alias Bonfire.Poll.{Choices, Questions, Question, Vote}
  alias Bonfire.Social.Edges
  alias Bonfire.Social.Objects

  @behaviour Bonfire.Common.QueryModule
  @behaviour Bonfire.Common.ContextModule
  def schema_module, do: Vote
  def query_module, do: __MODULE__

  @behaviour Bonfire.Federate.ActivityPub.FederationModules
  def federation_module,
    do: [
      "Answer",
      {"Create", "Answer"},
      {"Update", "Answer"}
    ]

  def scores,
    do: [
      {"∞", "Block", "ph:prohibit-fill",
       "I need to express a veto, because this would harm a person or group, or it goes against our shared values or goals"},
      {-2, "Disagree", "ph:smiley-sad-fill", "I am strongly opposed"},
      {-1, "Concerned", "ph:smiley-meh-fill",
       "I think this may be a mistake, or I have a different opinion"},
      {0, "Neutral", "ph:smiley-blank-fill", "Not relevant to me, I don't have an opinion"},
      {1, "Seems fine", "ph:smiley-fill", "I'm OK to try this for now"},
      {2, "Great", "ph:smiley-wink-fill",
       "This meets my needs and aligns with my values and goals"}
    ]

  def get(subject, object, opts \\ []) do
    if edges = maybe_module(Edges),
      do:
        edges.get(
          __MODULE__,
          subject,
          object,
          opts
          |> Keyword.put_new(:skip_boundary_check, true)
        ),
      else: {:error, :not_found}
  end

  def get!(subject, object, opts \\ []) do
    if edges = maybe_module(Edges),
      do:
        edges.get!(
          __MODULE__,
          subject,
          object,
          opts
          |> Keyword.put_new(:skip_boundary_check, true)
        )
  end

  def by_voter(subject, opts \\ []) when is_map(subject) or is_binary(subject) do
    opts = to_options(opts)

    opts
    # NOTE: `Edges.query_parent` filters use the PLURAL keys (`:subjects`/`:objects`);
    # a singular key falls through to "Filter params not recognised" and returns ALL votes
    |> Keyword.put(:subjects, subject)
    |> query(
      opts
      |> Keyword.put_new(:current_user, subject)
      |> Keyword.put_new(:skip_boundary_check, true)
    )
    |> repo().many()
  end

  def for_choice(choice, opts \\ []) when is_map(choice) or is_binary(choice) do
    opts = to_options(opts)

    opts
    |> Keyword.put(:objects, choice)
    |> query(
      opts
      |> Keyword.put_new(:skip_boundary_check, true)
    )
    |> repo().many()
  end

  def list(filters \\ [], opts \\ []),
    do:
      query(
        filters,
        to_options(opts)
        |> Keyword.put_new(:skip_boundary_check, true)
      )
      |> repo().many()

  @doc """
  Returns votes count or weighted total for a choice, only if the poll's results
  are visible to the viewer (see `Questions.results_visible?/2` and the instance
  `:results_visibility` policy).

  For weighted_multiple polls, returns the sum of weights for all votes on the choice.
  For other formats, returns the count of votes.
  Returns nil if results are not visible.
  """
  def calculate_if_visible(choice, poll, opts \\ []) do
    if results_visible?(choice, poll, opts) do
      case Map.get(poll, :voting_format, nil) || Bonfire.Poll.Questions.default_voting_format() do
        "weighted_multiple" ->
          for_choice(choice, opts)
          ~> calculate_total(poll)

        _ ->
          count(choice, opts)
      end
    else
      nil
    end
  end

  @doc """
  Returns the average vote weight (rounded) for a choice, gated on result
  visibility. Returns nil if results are not visible.
  """
  def calculate_average_if_visible(choice, poll, opts \\ []) do
    if results_visible?(choice, poll, opts) do
      weighting = Map.get(poll, :weighting, 1) || 1
      votes = for_choice(choice, opts) |> List.wrap()

      votes
      |> calculate_total(weighting)
      |> calculate_average_base_score(length(votes))
    else
      nil
    end
  end

  @doc """
  Whether a poll's results are visible to the viewer. Delegates to the single
  policy in `Questions.results_visible?/2`; the `choice` arg is unused (results
  visibility is a poll-level decision) but kept for the existing call sites.

  The API path (unlike the UI preview) doesn't precompute `viewer_voted?`, so we
  pass a lazy, request-memoized lookup: under `:after_vote` a voter sees results
  just as in the UI, while closed/owner/`:always` polls never run the query.
  """
  def results_visible?(_choice, poll, opts \\ []) do
    Questions.results_visible?(
      poll,
      Keyword.put_new(opts, :viewer_voted?, fn -> viewer_voted_once?(poll, opts) end)
    )
  end

  defp viewer_voted_once?(poll, opts) do
    with %{} = user <- current_user(opts),
         poll_id when is_binary(poll_id) <- id(poll) do
      key = {:poll_viewer_voted?, poll_id, id(user)}

      case Process.get(key) do
        nil ->
          voted? = MapSet.member?(voted_question_ids(user, [poll_id]), poll_id)
          Process.put(key, voted?)
          voted?

        cached ->
          cached
      end
    else
      _ -> false
    end
  end

  def count(filters \\ [], opts \\ [])

  def count(filters, opts) when is_list(filters) and is_list(opts) do
    if edges = maybe_module(Edges), do: edges.count(__MODULE__, filters, opts), else: 0
  end

  def count(%{} = user, object) when is_struct(object) or is_binary(object) do
    if edges = maybe_module(Edges),
      do: edges.count_for_subject(__MODULE__, user, object, skip_boundary_check: true),
      else: 0
  end

  # total votes cast for a single object (e.g. a poll Choice) — counted via the vote-edge query
  # (like `for_choice`/`counts_for_questions`), NOT a `vote_count` mixin preload: Choice is a
  # Needle.Virtual with no such denormalised mixin (only like/boost/etc have count mixins)
  def count(%{} = object, _), do: count([objects: object], skip_boundary_check: true)

  @doc """
  Total vote count per question, as a single grouped SQL query.
  Returns `%{question_id => count}`. Missing keys mean zero.

  Joins Ranked (choices belonging to a question) → Edge (votes targeting
  those choices) → Vote (filters edges to vote rows via `Vote.id == Edge.id`).
  """
  def counts_for_questions([]), do: %{}

  def counts_for_questions(question_ids) when is_list(question_ids) do
    question_ids
    |> questions_votes_query()
    |> group_by([ranked: r], r.scope_id)
    |> select([ranked: r, vote: v], {r.scope_id, count(v.id)})
    |> repo().all()
    |> Map.new()
  end

  def counts_for_questions(_), do: %{}

  @doc """
  Vote counts per CHOICE across the given question(s), as `%{choice_id => count}`, in ONE grouped query (avoids N+1 when formatting a poll's per-choice tallies, e.g. for outgoing AP federation).
  Same Ranked→Edge→Vote join as `counts_for_questions/1` but grouped by the choice (`ranked.item_id`).
  """
  def counts_for_choices([]), do: %{}

  def counts_for_choices(question_ids) when is_list(question_ids) do
    question_ids
    |> questions_votes_query()
    |> group_by([ranked: r], r.item_id)
    |> select([ranked: r, vote: v], {r.item_id, count(v.id)})
    |> repo().all()
    |> Map.new()
  end

  def counts_for_choices(_), do: %{}

  @doc """
  The subset of `question_ids` the `voter` has cast any vote on, as a `MapSet`.
  One grouped query; lets a glanceable widget show a per-poll "you've voted"
  state without loading each poll's full vote model. Empty for a nil voter.
  """
  def voted_question_ids(nil, _question_ids), do: MapSet.new()

  def voted_question_ids(voter, question_ids) do
    case {id(voter), question_ids(question_ids)} do
      {voter_id, [_ | _] = ids} when is_binary(voter_id) ->
        ids
        |> questions_votes_query()
        |> where([edge: e], e.subject_id == ^voter_id)
        |> distinct(true)
        |> select([ranked: r], r.scope_id)
        |> repo().all()
        |> MapSet.new()

      _ ->
        MapSet.new()
    end
  end

  @doc "Empty read model for a question's poll preview vote state."
  def empty_preview_vote_state,
    do: %{
      counts_by_choice_id: %{},
      vetoed_choice_ids: MapSet.new(),
      my_vote_weights: %{},
      score_histogram_by_choice_id: %{},
      voter_count: 0
    }

  @doc """
  Vote state for a single question preview.

  This keeps the preview component from deriving totals or viewer-specific
  state from preloaded vote edges. Use `preview_vote_state_for_questions/2`
  when rendering many polls.
  """
  def preview_vote_state_for_question(question, current_user \\ nil) do
    question_id = id(question)

    question
    |> List.wrap()
    |> preview_vote_state_for_questions(current_user)
    |> Map.get(question_id, empty_preview_vote_state())
  end

  @doc """
  Vote state for many question previews, keyed by question id.

  Each value contains:

    * `:counts_by_choice_id` - aggregate vote counts, `%{choice_id => count}`
    * `:vetoed_choice_ids` - choices with at least one veto vote
    * `:my_vote_weights` - the current viewer's own votes, `%{choice_id => weight}`
    * `:score_histogram_by_choice_id` - per-choice vote-weight histogram,
      `%{vote_weight => count}` (nil key = Block/veto)
    * `:voter_count` - distinct number of people who cast any vote on the
      question (the honest denominator for "% of voters" in multi-select polls,
      where the sum of per-choice counts overcounts people who picked several)

  Missing choices mean zero votes / no viewer vote.
  """
  def preview_vote_state_for_questions(questions, current_user \\ nil) do
    question_ids = question_ids(questions)
    tallies = tallies_for_questions(question_ids)
    my_votes_by_question = my_votes_for_questions(current_user, question_ids)

    Map.new(question_ids, fn question_id ->
      {question_id,
       tallies
       |> Map.fetch!(question_id)
       |> Map.put(:my_vote_weights, Map.get(my_votes_by_question, question_id, %{}))}
    end)
  end

  @doc """
  The tallies of many questions, keyed by question id, in two queries (the per-choice vote-weight histogram and the distinct voter count). Each value has `:counts_by_choice_id`, `:vetoed_choice_ids`, `:score_histogram_by_choice_id` and `:voter_count`, as in `preview_vote_state_for_questions/2`, without the viewer's own votes.
  """
  def tallies_for_questions(questions) do
    question_ids = question_ids(questions)
    histograms_by_question = score_histogram_for_questions(question_ids)
    voters_by_question = voter_counts_for_questions(question_ids)

    Map.new(question_ids, fn question_id ->
      histograms = Map.get(histograms_by_question, question_id, %{})

      {question_id,
       %{
         counts_by_choice_id: counts_from_histograms(histograms),
         vetoed_choice_ids: vetoed_from_histograms(histograms),
         score_histogram_by_choice_id: histograms,
         voter_count: Map.get(voters_by_question, question_id, 0)
       }}
    end)
  end

  @doc """
  The viewer's own votes on many questions, keyed by question id (`%{question_id => %{choice_id => weight}}`), in one query; no query for a nil viewer.
  """
  def my_votes_for_questions(voter, questions),
    do: voter_choice_weights_for_questions(voter, questions)

  # `counts_by_choice_id` and `vetoed_choice_ids` are derived in-memory from the
  # per-choice vote-weight histogram (a strict superset of both) instead of being
  # run as their own grouped queries — keeping the read model at three DB
  # round-trips, not five, no matter how many polls render.
  defp counts_from_histograms(choice_histograms) do
    Map.new(choice_histograms, fn {choice_id, buckets} ->
      {choice_id, buckets |> Map.values() |> Enum.sum()}
    end)
  end

  defp vetoed_from_histograms(choice_histograms) do
    for {choice_id, buckets} <- choice_histograms,
        Map.get(buckets, nil, 0) > 0,
        into: MapSet.new(),
        do: choice_id
  end

  # Per-choice histogram of vote weights for many questions, in one grouped query.
  # Returns %{question_id => %{choice_id => %{vote_weight => count}}}; the nil
  # vote_weight key counts Block/veto votes. Missing keys mean zero votes.
  defp score_histogram_for_questions(questions) do
    question_ids = question_ids(questions)

    if question_ids == [] do
      %{}
    else
      questions_votes_query(question_ids)
      |> group_by([ranked: r, vote: v], [r.scope_id, r.item_id, v.vote_weight])
      |> select([ranked: r, vote: v], {r.scope_id, r.item_id, v.vote_weight, count(v.id)})
      |> repo().all()
      |> nested_histogram_map()
    end
  end

  # Distinct number of people who cast any vote, per question, in one grouped
  # query. Returns `%{question_id => count}`. Unlike summing per-choice counts,
  # this counts each voter once even in multi-select polls — the honest
  # denominator for "% of voters who picked this option".
  defp voter_counts_for_questions(questions) do
    question_ids = question_ids(questions)

    if question_ids == [] do
      %{}
    else
      questions_votes_query(question_ids)
      |> group_by([ranked: r], r.scope_id)
      |> select([ranked: r, edge: e], {r.scope_id, count(e.subject_id, :distinct)})
      |> repo().all()
      |> Map.new()
    end
  end

  defp voter_choice_weights_for_questions(nil, _questions), do: %{}

  defp voter_choice_weights_for_questions(voter, questions) do
    question_ids = question_ids(questions)

    case {id(voter), question_ids} do
      {voter_id, [_ | _]} when is_binary(voter_id) ->
        questions_votes_query(question_ids)
        |> where([edge: e], e.subject_id == ^voter_id)
        |> select([ranked: r, vote: v], {r.scope_id, r.item_id, v.vote_weight})
        |> repo().all()
        |> nested_choice_map()

      _ ->
        %{}
    end
  end

  defp question_ids(questions) do
    questions
    |> List.wrap()
    |> Enum.map(&id/1)
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
  end

  defp nested_choice_map(rows) do
    Enum.reduce(rows, %{}, fn {question_id, choice_id, value}, acc ->
      put_nested_choice(acc, question_id, choice_id, value)
    end)
  end

  defp put_nested_choice(acc, question_id, choice_id, value) do
    Map.update(acc, question_id, %{choice_id => value}, &Map.put(&1, choice_id, value))
  end

  defp nested_histogram_map(rows) do
    Enum.reduce(rows, %{}, fn {question_id, choice_id, vote_weight, count}, acc ->
      put_nested_histogram(acc, question_id, choice_id, vote_weight, count)
    end)
  end

  @doc """
  Inserts a `count` at a `vote_weight` bucket into a 3-level histogram map
  `%{question_id => %{choice_id => %{vote_weight => count}}}`, building any
  missing levels on the way. The `nil` vote_weight bucket is Block/veto, kept
  distinct from the `0` (Neutral) bucket.

  ## Examples

      iex> Bonfire.Poll.Votes.put_nested_histogram(%{}, "q1", "c1", 1, 5)
      %{"q1" => %{"c1" => %{1 => 5}}}

      iex> Bonfire.Poll.Votes.put_nested_histogram(%{"q1" => %{"c1" => %{2 => 3}}}, "q1", "c1", 1, 2)
      %{"q1" => %{"c1" => %{2 => 3, 1 => 2}}}

      iex> Bonfire.Poll.Votes.put_nested_histogram(%{"q1" => %{"c1" => %{2 => 3}}}, "q1", "c2", nil, 1)
      %{"q1" => %{"c1" => %{2 => 3}, "c2" => %{nil => 1}}}

      iex> Bonfire.Poll.Votes.put_nested_histogram(%{"q1" => %{"c1" => %{2 => 3}}}, "q2", "c3", 0, 7)
      %{"q1" => %{"c1" => %{2 => 3}}, "q2" => %{"c3" => %{0 => 7}}}
  """
  def put_nested_histogram(acc, question_id, choice_id, vote_weight, count) do
    Map.update(
      acc,
      question_id,
      %{choice_id => %{vote_weight => count}},
      &Map.update(&1, choice_id, %{vote_weight => count}, fn choice_hist ->
        Map.put(choice_hist, vote_weight, count)
      end)
    )
  end

  defp questions_votes_query(question_ids) do
    from(r in Bonfire.Data.Assort.Ranked,
      as: :ranked,
      join: e in Bonfire.Data.Edges.Edge,
      as: :edge,
      on: e.object_id == r.item_id,
      join: v in Bonfire.Poll.Vote,
      as: :vote,
      on: v.id == e.id,
      where: r.scope_id in ^question_ids
    )
  end

  def vote(voter, question, choices, opts \\ [])

  def vote(%{} = voter, question, choices, opts) when is_binary(question) do
    with {:ok, question} <-
           Bonfire.Poll.Questions.read(
             question,
             opts ++
               [
                 current_user: voter,
                 # FIXME: temp until we run fixtures with vote verb
                 # TODO: who may vote, and who may propose options, as boundary dimensions with presets, the way groups and events set who may join or attend
                 verbs: [:vote]
               ]
           ) do
      # already checked for `:vote` by the read above
      do_vote(voter, question, choices, opts)
    else
      _ ->
        error(question, l("Sorry, you cannot vote on this"))
    end
  end

  def vote(voter, question, choices, opts) do
    if Bonfire.Boundaries.can?(voter, :vote, question) do
      do_vote(voter, question, choices, opts)
    else
      error(question, l("Sorry, you cannot vote on this"))
    end
  end

  defp do_vote(voter, question, choices, opts) do
    if not Bonfire.Poll.Questions.voting_open?(question) do
      {:error, "Voting is not open for this poll"}
    else
      voting_format = voting_format(question)

      if voting_format == "single" and length(choices) > 1 do
        {:error, "Only one choice allowed for single-choice polls"}
      else
        # multiple choice
        with {:ok, loaded_choices} <- load_choices(question, choices, voter, opts),
             :ok <- maybe_replace_previous_vote(voter, question, voting_format, loaded_choices),
             {:ok, votes} when is_list(votes) <-
               loaded_choices
               |> Enum.map(&register_vote_choice(voter, question, &1, opts))
               |> all_oks_or_error(),
             {:ok, vote_activity} <- send_vote_activity(voter, question, votes, opts) do
          remember_voted(voter, question)
          {:ok, vote_activity}
        end
      end
    end
  end

  defp voting_format(question),
    do: Map.get(question, :voting_format, nil) || Bonfire.Poll.Questions.default_voting_format()

  # a person holds one vote on a single-choice poll, so a new ballot replaces the last one (other formats keep theirs): this deletes the pointers of the voter's earlier votes, so the `Vote` rows and their edges go with them
  defp maybe_replace_previous_vote(voter, question, "single", [_ | _] = loaded_choices) do
    kept_ids = Enum.map(loaded_choices, fn {choice, _weight} -> id(choice) end)

    old_vote_ids =
      from(e in Bonfire.Data.Edges.Edge,
        join: r in Bonfire.Data.Assort.Ranked,
        on: r.item_id == e.object_id,
        where:
          e.table_id == ^Bonfire.Common.Types.table_id(Vote) and e.subject_id == ^id(voter) and
            r.scope_id == ^id(question) and r.item_id not in ^kept_ids,
        select: e.id
      )

    repo().delete_all(from(p in Needle.Pointer, where: p.id in subquery(old_vote_ids)))
    :ok
  end

  defp maybe_replace_previous_vote(_voter, _question, _format, _loaded_choices), do: :ok

  defp voted_cache_key(voter), do: "poll_voted_question_ids:#{id(voter)}"

  # How long the per-user list of voted question ids is kept; a restart or expiry just means
  # voted polls can show again in the dashboard widget until the next vote.
  defp voted_cache_ttl,
    do: Config.get([:bonfire_poll, :voted_ids_cache_ttl], to_timeout(hour: 24))

  @doc """
  Question ids the user voted on since their list was last cached (a cache read only, never a query;
  an empty set on a miss). Written by `vote/4`, read by the "Polls closing soon" widget to hide polls
  the viewer already voted on.
  """
  def cached_voted_question_ids(nil), do: MapSet.new()

  def cached_voted_question_ids(voter) do
    case Cache.get(voted_cache_key(voter)) do
      {:ok, %MapSet{} = ids} -> ids
      _ -> MapSet.new()
    end
  end

  defp remember_voted(voter, question) do
    if id(voter) do
      Cache.put(
        voted_cache_key(voter),
        MapSet.put(cached_voted_question_ids(voter), id(question)),
        expire: voted_cache_ttl()
      )
    end
  end

  # The whole ballot is refused if any id is not a choice ranked under this question, or any score is off the scale. The boundary check stays skipped for the choices themselves, because the `:vote` check on the question covers its own choices.
  defp load_choices(question, choices_weights, voter, opts) do
    with {:ok, weights} <- ballot_weights(choices_weights, voting_format(question)),
         choice_ids = Map.keys(weights),
         :ok <- ensure_own_choices(question, choice_ids) do
      load_own_choices(choice_ids, weights, voter, opts)
    end
  end

  defp ensure_own_choices(_question, []), do: :ok

  defp ensure_own_choices(question, choice_ids) do
    own_count =
      from(r in Bonfire.Data.Assort.Ranked,
        where: r.scope_id == ^id(question) and r.item_id in ^choice_ids,
        select: count(r.item_id, :distinct)
      )
      |> repo().one()

    if own_count == length(choice_ids),
      do: :ok,
      else: {:error, l("Some of these options are not part of this poll")}
  end

  # `%{choice_id => weight}`, with every id a valid ID and every weight checked against the format
  defp ballot_weights(choices_weights, format) do
    List.wrap(choices_weights)
    |> Enum.reduce_while({:ok, %{}}, fn
      %{choice_id: cid} = entry, {:ok, acc} ->
        with choice_id when is_binary(choice_id) <- Types.uid(cid),
             {:ok, weight} <- checked_weight(format, Map.get(entry, :weight)) do
          {:cont, {:ok, Map.put(acc, choice_id, weight)}}
        else
          nil -> {:halt, {:error, l("Some of these options are not part of this poll")}}
          error -> {:halt, error}
        end

      _, acc ->
        {:cont, acc}
    end)
  end

  # only a weighted poll takes a score, from the `scores/0` scale (Block is sent as "∞" and stored as `nil`); every other format counts each vote as 1
  defp checked_weight("weighted_multiple", weight) when weight in [nil, ""], do: {:ok, 1}

  defp checked_weight("weighted_multiple", weight) do
    allowed = Enum.map(scores(), &elem(&1, 0))

    with {:ok, parsed} <- parse_weight(weight),
         true <- parsed in allowed do
      {:ok, parsed}
    else
      _ -> {:error, l("That score is not on the scale")}
    end
  end

  defp checked_weight(_format, _weight), do: {:ok, 1}

  defp parse_weight(weight) when is_integer(weight) or weight == "∞", do: {:ok, weight}

  defp parse_weight(weight) when is_binary(weight) do
    case Integer.parse(weight) do
      {int, ""} -> {:ok, int}
      _ -> :error
    end
  end

  defp parse_weight(_), do: :error

  defp load_own_choices(choice_ids, weights, voter, opts) do
    choice_ids
    #  TODO: if choices are already loaded, use those (and maybe re-check boundaries) instead of reloading them
    |> Bonfire.Boundaries.load_pointers!(
      opts ++
        [
          current_user: voter,
          skip_boundary_check: true
        ]
    )
    |> then(fn choices ->
      if objects = maybe_module(Objects), do: objects.preload_creator(choices), else: choices
    end)
    |> Enum.map(fn %{id: id} = choice -> {choice, weights[id]} end)
    |> then(fn loaded ->
      if length(loaded) == length(choice_ids),
        do: {:ok, loaded},
        else: {:error, l("Some of these options are not part of this poll")}
    end)
  end

  def register_vote_choice(voter, question, choice, opts \\ [])

  def register_vote_choice(%{} = voter, %{} = _question, {choice, weight}, opts) do
    case do_create_vote_choice(voter, choice, weight, opts) do
      {:ok, vote} ->
        {:ok, vote}

      {:error, e} ->
        # already voted on this choice (the unique index rejected the insert), so the re-vote replaces the weight
        case get(voter, choice) do
          {:ok, vote} ->
            vote
            |> Vote.changeset(%{vote_weight: weight || 1})
            |> repo().update()

          _ ->
            error(e)
        end
    end
  end

  defp do_create_vote_choice(voter, choice, weight, opts) do
    if edges = maybe_module(Edges) do
      # don't create an activity or set ACLs on each individual vote on a choice, since we do that in `send_vote_activity/4` instead
      edges.changeset_base_with_creator(Vote, voter, choice, opts)
      |> Vote.changeset(%{vote_weight: weight || 1})
      |> edges.insert(voter, choice)
    else
      {:error, :not_found}
    end
  end

  def send_vote_activity(%{} = voter, %{} = question, registered_votes, opts) do
    objects = maybe_module(Objects)

    question = if objects, do: objects.preload_creator(question), else: question

    object_creator =
      opts[:object_creator] ||
        if(objects, do: objects.object_creator(question))

    choice_creators =
      registered_votes
      |> List.wrap()
      |> Enum.map(&(objects && objects.object_creator(e(&1, :edge, :object, nil))))

    # Notify the question's creator and any chosen-option proposers, but never
    # the voter themselves. `maybe_creator_notification/3` only self-suppresses a
    # *single* creator, so we filter the voter out across all creators here.
    notify_creators =
      [object_creator | List.wrap(choice_creators)]
      |> Enum.reject(&is_nil/1)
      |> Enum.reject(&(id(&1) == id(voter)))
      |> Enum.uniq_by(&id/1)

    opts =
      [
        # TODO: make configurable
        boundary: "mentions",
        to_circles: [Enums.id(object_creator), Enums.ids(choice_creators)],
        to_feeds: if(notify_creators == [], do: [], else: [notifications: notify_creators])
      ] ++ List.wrap(opts)

    case do_create_vote_activity(voter, question, opts) do
      {:ok, vote_activity} ->
        vote_activity
        |> Map.put(:votes, registered_votes)
        # federate the vote (see `ap_publish_activity/3`); no-op for remote voters
        |> then(fn vote_activity ->
          if social = maybe_module(Bonfire.Social),
            do: social.maybe_federate_and_gift_wrap_activity(voter, vote_activity),
            else: {:ok, vote_activity}
        end)

      {:error, e} ->
        case get(voter, question) do
          {:ok, vote_activity} ->
            {:ok,
             vote_activity
             |> Map.put(:votes, registered_votes)}

          _ ->
            error(e)
        end
    end
  end

  defp do_create_vote_activity(voter, question, opts) do
    if edges = maybe_module(Edges) do
      edges.changeset(Vote, voter, :vote, question, opts)
      |> edges.insert(voter, question)
    else
      {:error, :not_found}
    end
  end

  defp query_base(filters, opts) do
    if edges = maybe_module(Edges), do: edges.query_parent(Vote, filters, opts)
  end

  def query(filters, opts) do
    query_base(filters, opts)
  end

  @doc """
  Sums the weights of all votes for a choice.

  ## Examples

      iex> Bonfire.Poll.Votes.calculate_total([%{vote_weight: 2}, %{vote_weight: 1}], 1)
      3

      iex> Bonfire.Poll.Votes.calculate_total([%{vote_weight: -1}, %{vote_weight: 2}], 2)
      0
  """
  def calculate_total(votes, weighting, sum \\ 0)

  def calculate_total(nil, _weighting, nil), do: nil
  def calculate_total(_vote_weight, _weighting, nil), do: nil

  def calculate_total(votes, %{weighting: weighting} = _question, sum),
    do: calculate_total(votes, weighting, sum)

  def calculate_total(votes, weighting, sum) when is_list(votes) do
    votes
    |> Enum.reduce(sum, fn vote, sum ->
      calculate_total(vote, weighting, sum)
    end)
  end

  def calculate_total(%{vote_weight: vote_weight} = _vote, weighting, sum),
    do: calculate_total(vote_weight, weighting, sum)

  def calculate_total(%{vote: %{vote_weight: vote_weight}}, weighting, sum),
    do: calculate_total(vote_weight, weighting, sum)

  def calculate_total(vote_weight, weighting, sum) do
    case vote_weight do
      nil -> nil
      vote when vote < 0 -> vote * weighting + sum
      vote -> vote + sum
    end
  end

  @doc """
  Returns the average base score (rounded) for a choice.

  ## Examples

      iex> Bonfire.Poll.Votes.calculate_average_base_score(3, 2)
      2

      iex> Bonfire.Poll.Votes.calculate_average_base_score(nil, 2)
      nil

      iex> Bonfire.Poll.Votes.calculate_average_base_score(0, 0)
      0
  """
  def calculate_average_base_score(nil, _num_voters), do: nil
  def calculate_average_base_score(_, nil), do: nil
  def calculate_average_base_score([], _), do: nil

  def calculate_average_base_score(total, num_voters)
      when is_integer(total) and is_integer(num_voters) do
    if num_voters > 0 do
      i = total / num_voters
      round(i)
    else
      0
    end
  end

  def calculate_average_base_score(votes, %Question{} = question)
      when is_list(votes) and votes != [] do
    calculate_total(votes, question)
    |> calculate_average_base_score(length(votes))
  end

  def get_average_emoji(total, num_voters, %{} = _question, scores \\ scores()) do
    case calculate_average_base_score(total, num_voters) do
      nil -> find_score("∞", scores)
      value -> find_score(round(value), scores)
    end
  end

  defp find_score(value, scores) do
    Enum.find(scores, fn
      {^value, _, _, _} -> true
      _ -> false
    end)
  end

  @doc """
  Prepares outgoing federation for a vote: one `Create` of an `Answer` per chosen option: the object's `name` is the option's text, `inReplyTo` is the Question, and it is addressed only to the poll's author (not public). Our `Answer` type is rewritten to `Note` on the wire by `ActivityPub.Federator.Transformer.prepare_outgoing/1`, per Mastodon semantics.

  Called by the federation dispatcher with the question-level `Vote` edge (voter→question); the per-choice Vote edges are (re)queried here since the worker reloads the vote by id.
  """
  def ap_publish_activity(subject, _verb, vote) do
    vote = repo().maybe_preload(vote, :edge)
    voter_id = id(subject) || e(vote, :edge, :subject_id, nil)
    question_id = e(vote, :edge, :object_id, nil)

    with {:ok, actor} <- ActivityPub.Actor.get_cached(pointer: voter_id),
         {:ok, question_ap} <- ActivityPub.Object.get_cached(pointer: question_id) do
      question_ap_id = question_ap.data["id"]

      # the poll author's AP id, straight from the question's AP object (works for remote and local polls)
      to =
        ActivityPub.Object.actor_id_from_data(question_ap.data)
        |> List.wrap()

      case voted_choices(voter_id, question_id) do
        [] ->
          error(vote, "No voted choices found to federate")

        choice_votes ->
          # one Create per chosen option (each `ActivityPub.create` publishes itself);
          # return the last one to satisfy the single-activity dispatcher contract
          Enum.reduce_while(choice_votes, nil, fn {choice_vote_id, name}, _acc ->
            case ActivityPub.create(%{
                   pointer: choice_vote_id,
                   local: true,
                   actor: actor,
                   to: to,
                   object: %{
                     "type" => "Answer",
                     "attributedTo" => actor.ap_id,
                     "name" => name,
                     "inReplyTo" => question_ap_id,
                     "to" => to
                   }
                 }) do
              {:ok, ap_activity} -> {:cont, {:ok, ap_activity}}
              e -> {:halt, error(e, "Could not federate the vote for option: #{name}")}
            end
          end)
      end
    else
      {:error, :not_found} ->
        :ignore

      e ->
        error(e)
    end
  end

  # the voter's per-choice Vote edges on a question, as `{choice_vote_id, option_name}` tuples
  defp voted_choices(voter_id, question_id) do
    choice_votes =
      [question_id]
      |> questions_votes_query()
      |> where([edge: e], e.subject_id == ^voter_id)
      |> select([ranked: r, vote: v], {v.id, r.item_id})
      |> repo().all()

    choice_names =
      choice_votes
      |> Enum.map(&elem(&1, 1))
      |> Bonfire.Common.Needles.list!(skip_boundary_check: true)
      |> repo().maybe_preload(:post_content)
      |> Map.new(fn choice ->
        {id(choice),
         e(choice, :post_content, :name, nil) || e(choice, :post_content, :summary, nil) ||
           e(choice, :post_content, :html_body, nil)}
      end)

    Enum.map(choice_votes, fn {vote_id, choice_id} -> {vote_id, choice_names[choice_id]} end)
  end

  # For incoming votes (Create activities with Note objects)
  def ap_receive_activity(
        creator,
        %{data: %{"type" => "Create"}} = activity,
        %{
          data: %{
            "type" => type,
            "name" => option_name,
            "inReplyTo" => question_uri
          }
        } = ap_object
      )
      when is_binary(option_name) and is_in(type, ["Answer", "Note"]) do
    # Find local question by URI
    with {:ok, question} <-
           Questions.get_by_uri(question_uri, current_user: creator, verbs: [:read, :vote]),
         {:ok, choice} <- Choices.find_choice_by_name(question, option_name) do
      # Record vote (`vote/4` takes a list of `%{choice_id: _}` maps)
      vote(creator, question, [%{choice_id: id(choice)}], [])
    else
      e ->
        warn(
          e,
          "Could not process incoming reply as a vote, falling back to normal reply handling"
        )

        maybe_apply(Bonfire.Posts, :ap_receive_activity, [creator, activity, ap_object])
    end
  end

  def ap_receive_activity(
        creator,
        activity,
        %{"id" => _} = ap_object
      ) do
    ap_receive_activity(creator, activity, %{data: ap_object})
  end
end
