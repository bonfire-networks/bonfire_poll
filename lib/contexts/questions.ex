defmodule Bonfire.Poll.Questions do
  use Bonfire.Common.Utils
  use Bonfire.Common.Repo
  # import Bonfire.Poll
  import ActivityPub.Config, only: [is_in: 2]
  import Bonfire.Boundaries.Queries

  alias Bonfire.Poll.Question
  alias Bonfire.Poll.Choices
  alias Bonfire.Poll.Votes
  alias Bonfire.Social.Objects

  @behaviour Bonfire.Common.QueryModule
  @behaviour Bonfire.Common.ContextModule
  def schema_module, do: Question
  def query_module, do: __MODULE__

  @behaviour Bonfire.Federate.ActivityPub.FederationModules
  def federation_module,
    do: [
      "Question",
      {"Update", "Question"}
    ]

  def default_voting_format, do: Config.get([:bonfire_poll, :default_voting_format], "single")

  def create(options \\ []) do
    # a poll's options are its primary content, so (like Mastodon) don't require a body
    with {:ok, question} <-
           run_epic(:create, options ++ [content_optional: true]) do
      # #  TODO: add in an Epic instead?
      # Choices.simple_create_and_put(options[:question_attrs][:choices] || [], question, options)
      # |> debug("choices added")

      {:ok,
       question
       # TODO: use data we already have
       |> repo().maybe_preload(choices: [:post_content])}
    end
  end

  defp run_epic(type, options, module \\ __MODULE__, on \\ :question) do
    # settings: acts read the user's settings (eg. to check which modules are enabled for them)
    options = repo().maybe_preload_in_opts(options, :current_user, :settings)

    Bonfire.Epics.run_epic(module, type, Keyword.put(options, :on, on))
  end

  def changeset(question \\ %Bonfire.Poll.Question{}, attrs, opts) do
    changeset = base_changeset(question, attrs)

    if post_contents = maybe_module(Bonfire.Social.PostContents),
      do: post_contents.cast(changeset, attrs, current_user(opts), opts[:boundary], opts),
      else: changeset
  end

  def base_changeset(question \\ %Bonfire.Poll.Question{}, attrs) do
    # Ensure voting_format is present in question_attrs or set to default
    attrs =
      attrs
      |> Map.put_new(:voting_format, default_voting_format())

    Question.changeset(question, attrs)
  end

  def create_simple(%Question{} = question, opts) do
    question
    |> changeset(question, opts)
    |> create_simple(opts)
  end

  def create_simple(%Ecto.Changeset{} = changeset, _opts) do
    changeset
    |> repo().insert()
  end

  def create_simple(%{} = attrs, opts) do
    attrs
    |> changeset(attrs, opts)
    |> create_simple(opts)
  end

  def read(post_id, opts_or_socket_or_current_user \\ [])
      when is_binary(post_id) do
    # one object is OPENED, so `[:read]` unless the caller asks for more (a vote asks `[:read, :vote]`). Checked once, in `query/2`, as `Posts.read/2` does: `query/2` alone would check the listing default, and `Objects.read` then `[:read]` again
    opts =
      to_options(opts_or_socket_or_current_user)
      |> Keyword.put_new(:verbs, [:read])

    query = query([id: post_id], opts)

    if objects = maybe_module(Objects) do
      objects.read(query, Keyword.put(opts, :skip_boundary_check, true))
      |> repo().maybe_preload(choices: [:post_content])
    else
      {:error, :not_found}
    end
  end

  @doc "Returns true if voting is currently open for the poll."
  def voting_open?(%Question{voting_dates: voting_dates}) do
    now = DateTime.utc_now()

    case voting_dates do
      [start, end_dt] when not is_nil(start) and not is_nil(end_dt) ->
        DateTime.compare(now, start) != :lt and DateTime.compare(now, end_dt) == :lt

      [start | _] when not is_nil(start) ->
        DateTime.compare(now, start) != :lt

      _ ->
        false
    end
  end

  def voting_open?(_), do: false

  @doc "Returns true if voting has ended for the poll."
  def voting_ended?(%Question{voting_dates: voting_dates}) do
    case end_date(voting_dates) do
      nil -> false
      end_dt -> DateTime.compare(DateTime.utc_now(), end_dt) == :gt
    end
  end

  def voting_ended?(_), do: false

  @doc """
  Instance-wide policy for when poll results become visible to non-owners.
  Override in `config :bonfire_poll, :results_visibility`. One of:
  `:after_vote` (default) · `:after_close` · `:always`.
  """
  def results_visibility_policy,
    do: Config.get([:bonfire_poll, :results_visibility], :after_vote)

  @doc """
  Single source of truth for whether a poll's results are visible to the viewer,
  used by both the LiveView preview and the GraphQL resolvers (which previously
  applied two slightly different rules).

  The poll's owner/editor always sees results. Otherwise the instance
  `results_visibility_policy/0` decides: `:always`, `:after_close` (only once
  voting ends), or `:after_vote` (once the viewer has voted, or after close). A
  per-poll `hide_results` always defers to close, regardless of policy.

  `opts`: `:current_user`, `:viewer_voted?` (defaults `false`; a `0`-arity fun is
  accepted and only called when the `:after_vote` branch needs it, so callers can
  defer a "did they vote?" query), and `:ended?` / `:policy` to override the
  computed close-state / instance policy (the preview passes its already-computed
  values; tests pass them explicitly).
  """
  def results_visible?(question, opts \\ []) do
    current_user = current_user(opts)
    ended? = if Keyword.has_key?(opts, :ended?), do: opts[:ended?], else: voting_ended?(question)

    cond do
      current_user && Bonfire.Boundaries.can?(current_user, :edit, question) ->
        true

      e(question, :hide_results, false) and not ended? ->
        false

      true ->
        case opts[:policy] || results_visibility_policy() do
          :always -> true
          :after_close -> ended?
          _after_vote -> ended? or viewer_voted?(opts[:viewer_voted?])
        end
    end
  end

  defp viewer_voted?(value) when is_function(value, 0), do: value.() == true
  defp viewer_voted?(value), do: value == true

  @doc "Returns true if proposal period is currently open for the poll."
  def proposal_open?(%Question{proposal_dates: proposal_dates}) do
    now = DateTime.utc_now()

    case proposal_dates do
      [start, end_dt] when not is_nil(start) and not is_nil(end_dt) ->
        DateTime.compare(now, start) != :lt and DateTime.compare(now, end_dt) == :lt

      [start | _] when not is_nil(start) ->
        DateTime.compare(now, start) != :lt

      _ ->
        false
    end
  end

  def proposal_open?(_), do: false

  @doc "Returns true if proposal period has ended for the poll."
  def proposal_ended?(%Question{proposal_dates: proposal_dates}) do
    case end_date(proposal_dates) do
      nil -> false
      end_dt -> DateTime.compare(DateTime.utc_now(), end_dt) == :gt
    end
  end

  def proposal_ended?(_), do: false

  def end_date([_start, end_date]), do: end_date
  def end_date(_), do: nil

  @doc "Returns the ActivityPub options key (oneOf/anyOf) based on voting format"
  def options_key_for_voting_format(voting_format) do
    case voting_format || default_voting_format() do
      "single" -> "oneOf"
      "multiple" -> "anyOf"
      "weighted_multiple" -> "anyOf"
      _ -> "anyOf"
    end
  end

  @doc "Detects which options key (oneOf/anyOf) exists in ActivityPub data"
  def options_key_from_ap_data(ap_data) when is_map(ap_data) do
    cond do
      Map.has_key?(ap_data, "oneOf") -> "oneOf"
      Map.has_key?(ap_data, "anyOf") -> "anyOf"
      true -> nil
    end
  end

  def options_key_from_ap_data(_), do: nil

  @doc "List polls created by the user and which are in their outbox, which are not replies"
  def list_by(by_user, opts \\ []) do
    # query FeedPublish
    # [posts_by: {by_user, &filter/3}]
    if objects = maybe_module(Objects),
      do:
        objects.maybe_filter(query_base(), {:creators, by_user})
        |> list_paginated(to_options(opts) ++ [subject_user: by_user]),
      else: []
  end

  @doc """
  Polls whose voting phase is currently open, ordered by closing time
  (soonest first). Useful for "closing soon" dashboard widgets.

  Filters on `voting_dates[1] <= now < voting_dates[2]` so it also
  excludes polls still in their proposal phase.

  Preloads the creator (for attribution). Vote counts are intentionally
  *not* preloaded as `object_voted` — use `vote_counts_for_questions/1`
  to fetch them as a single aggregate so a popular poll doesn't load
  thousands of vote rows just to be counted.
  """
  def list_closing_soon(opts \\ [], limit \\ 3) do
    now = DateTime.utc_now()

    query_base()
    # with the avatar, which each card's byline shows
    |> proload(created: [creator: [:character, profile: [:icon]]])
    |> where([main_object: q], not is_nil(q.voting_dates))
    |> where([main_object: q], fragment("?[1]", q.voting_dates) <= ^now)
    |> where([main_object: q], fragment("?[2]", q.voting_dates) > ^now)
    |> order_by([main_object: q], asc: fragment("?[2]", q.voting_dates))
    |> limit(^limit)
    |> boundarise(main_object.id, opts)
    |> then(fn query ->
      # for the widget, which follows the instance's choice of local only or everywhere
      feeds = if opts[:widget_origin], do: maybe_module(Bonfire.Social.Feeds)

      if feeds,
        do:
          feeds.maybe_widget_local_only(query, [
            {:main_object, :id},
            {:created, :creator_id}
          ]),
        else: query
    end)
    |> repo().all()
    # Preload the choices so the full poll preview can render its options.
    # Vote counts are still fetched as a separate aggregate (see moduledoc),
    # not per-row, so a popular poll doesn't load thousands of vote rows.
    |> repo().maybe_preload(choices: [:post_content, created: [creator: [:profile, :character]]])
  end

  @doc """
  Total vote count per question, as a single grouped SQL query.
  Returns `%{question_id => count}`. Missing keys mean zero.

  Delegates to `Bonfire.Poll.Votes.counts_for_questions/1` — the join
  reaches across `Edge`/`Vote` schemas which belong in the Votes context.
  """
  defdelegate vote_counts_for_questions(question_ids), to: Votes, as: :counts_for_questions

  # --- "Polls closing soon" widget loader (cached for guests and for everyone signed in) ---

  @doc """
  `%{polls}` for the "Polls closing soon" widget — the open polls closing soonest, with their
  choices preloaded so the full preview can render. Cached per limit for 1h, once for guests and once for everyone signed in, each loaded as that circle (`Bonfire.Boundaries.Circles.query_as_circle/1`) rather than as one user, so nobody's restricted polls reach anyone else (the widget then drops what each viewer may not see, eg. from someone they blocked), and self-busts
  when most of the cached polls have already ended (so a stale list doesn't linger). Pass the
  standard `:cache` opt (`cache: :refresh` busts + recomputes — the widget's manual refresh button;
  the key is built once by `closing_soon_cache_key/2`). (The widget shows no vote counts; it drops
  ended polls and the ones the viewer voted on when rendering.)
  """
  def closing_soon_widget(current_user, limit, opts \\ []) do
    {circle, as_circle_opts} = Bonfire.Boundaries.Circles.query_as_circle(current_user)
    cache_key = closing_soon_circle_key(circle, limit)
    result = closing_soon_cached(limit, as_circle_opts, cache_key, opts)

    case result do
      %{polls: polls} ->
        if mostly_ended?(polls) do
          # stale list lingered — bust + recompute (drop any one-shot :cache verb already applied)
          closing_soon_cached(limit, as_circle_opts, cache_key, cache: :refresh)
        else
          result
        end

      # e.g. `cache: :reset` returned the remove result — nothing to post-process
      other ->
        other
    end
  end

  defp closing_soon_cached(limit, as_circle_opts, cache_key, opts) do
    Cache.maybe_apply_cached(
      &do_closing_soon/2,
      [limit, as_circle_opts],
      opts
      |> Keyword.put(:cache_key, cache_key)
      |> Keyword.put_new(:expire, :timer.minutes(60))
    )
  end

  defp do_closing_soon(limit, as_circle_opts) do
    polls = list_closing_soon(as_circle_opts ++ [widget_origin: true], limit)
    # Only the poll list is cached; the widget shows no counts or own votes.
    %{polls: polls}
  end

  @doc "Cache key for `closing_soon_widget/3`, the same for everyone signed in, and another for guests. Used by both the loader and any reset, so they can't drift."
  def closing_soon_cache_key(current_user, limit) do
    {circle, _opts} = Bonfire.Boundaries.Circles.query_as_circle(current_user)
    closing_soon_circle_key(circle, limit)
  end

  defp closing_soon_circle_key(circle, limit) do
    origin_key =
      if feeds = maybe_module(Bonfire.Social.Feeds), do: feeds.widget_origin_key()

    "widget_polls_closing_soon:#{circle}:#{limit}:#{origin_key}"
  end

  defp mostly_ended?([]), do: false

  defp mostly_ended?(polls) when is_list(polls) do
    ended_count = Enum.count(polls, &voting_ended?/1)
    ended_count >= length(polls) / 2
  end

  defp mostly_ended?(_), do: false

  @doc "List posts with pagination"
  def list_paginated(filters, opts \\ [])

  def list_paginated(filters, opts)
      when is_list(filters) or is_struct(filters) do
    query =
      filters
      # |> debug("filters")
      |> query_paginated(opts)

    if objects = maybe_module(Objects), do: objects.list_paginated(query, opts)

    # |> debug()
  end

  @doc "Query posts with pagination"
  def query_paginated(filters, opts \\ [])

  def query_paginated([], opts), do: query_paginated(query_base(), opts)

  def query_paginated(filters, opts)
      when is_list(filters) or is_struct(filters) do
    if objects = maybe_module(Objects), do: objects.list_query(filters, opts)
    # |> proload([:post_content])
  end

  # query_paginated(filters \\ [], current_user_or_socket_or_opts \\ [],  query \\ FeedPublish)
  def query_paginated({a, b}, opts), do: query_paginated([{a, b}], opts)

  def query(filters \\ [], opts \\ nil)

  def query(filters, opts) when is_list(filters) or is_tuple(filters) do
    query_base()
    |> query_filter(filters, nil, nil)
    |> boundarise(main_object.id, opts)
  end

  defp query_base do
    from(main_object in Question, as: :main_object)
    |> proload([:post_content])

    # , choices: {"choice_", [:post_content]}
  end

  def replace_choices(creator, %Question{} = question, choices) do
    # First remove existing choices
    # TODO: optimise
    Enum.each(question.choices || [], fn choice ->
      Choices.remove_choice(choice.id, question.id)
    end)

    # Then add new choices
    update_choices(creator, question, choices)
  end

  def update_choices(creator, %Question{} = question, choices) do
    with {:ok, _} <-
           Bonfire.Poll.Choices.simple_create_and_put(nil, choices || [], question,
             current_user: creator
           ) do
      # TODO: reload question with updated choices, or add them to the existing struct?
      {:ok, question}
    end
  end

  def update_question(creator, %Question{} = question, attrs, opts) do
    # TODO: check permission?
    question
    |> changeset(attrs, opts |> Keyword.put_new(:current_user, creator))
    |> repo().update()
  end

  def get_by_uri(uri, opts \\ []) do
    case pointer_id_by_uri(uri) do
      nil -> {:error, :not_found}
      id -> read(id, opts)
    end
  end

  # Resolves a question's canonical URL to its local pointer ID, without fetching: remote questions have a `Peered` record, but local ones do NOT (Peered only records remote URIs) so for those, look up the cached AP object's pointer, or extract the pointer ULID embedded in the local canonical URL.
  defp pointer_id_by_uri(uri) do
    peered = maybe_module(Bonfire.Federate.ActivityPub.Peered)

    case peered && peered.get_by_uri(uri) do
      {:ok, %{id: id}} -> id
      _ -> pointer_id_by_ap_object(uri)
    end
  end

  defp pointer_id_by_ap_object(uri) do
    case ActivityPub.Object.get_cached(ap_id: uri) do
      {:ok, %{pointer_id: id}} when is_binary(id) ->
        id

      _ ->
        if adapter_utils = maybe_module(Bonfire.Federate.ActivityPub.AdapterUtils),
          do: adapter_utils.pointer_id_from_url(uri)
    end
  end

  @doc """
  Serializes a poll question as an ActivityStreams Question object and wraps in a Create/Update activity for federation.

  ## Parameters
  - subject: who is performing the action
  - verb: :create or :update
  - question: poll question struct
  """
  def ap_publish_activity(subject, verb, question) do
    subject = Bonfire.Federate.ActivityPub.AdapterUtils.ap_outgoing_subject(subject, question)

    # Preload choices and votes
    question =
      question
      |> repo().maybe_preload(choices: [:post_content])

    choices = question.choices || []

    # Determine voting format and options key
    options_key = options_key_for_voting_format(question.voting_format)

    # one grouped query for all choices' tallies (was an N+1 `Votes.for_choice` per choice)
    vote_counts = Votes.counts_for_choices([id(question)])

    # Build choices array
    options =
      Enum.map(choices, fn choice ->
        name = e(choice, :post_content, :name, nil)
        summary = e(choice, :post_content, :summary, nil)
        content = e(choice, :post_content, :html_body, nil)

        %{
          "type" => "Note",
          "name" => name || summary || content,
          "summary" => if(name, do: summary),
          "content" => if(name || summary, do: content),
          "replies" => %{
            "type" => "Collection",
            "totalItems" => Map.get(vote_counts, id(choice), 0)
          }
        }
      end)

    # Distinct voters count
    # voters_count = votes |> Enum.map(& &1.user_id) |> Enum.uniq() |> length()

    # the shared builder does the content, media, interaction policy and addressing; the poll-specific fields are composed on top of its Note
    question_obj_fun = fn main_obj, _context ->
      {main_obj
       |> Map.merge(%{
         "type" => "Question",
         "id" => URIs.canonical_url(question),
         "endTime" => DatesTimes.to_iso8601(end_date(question.voting_dates || [])),
         "closed" =>
           if(voting_ended?(question),
             do: DatesTimes.to_iso8601(end_date(question.voting_dates || []))
           )
         # "votersCount" => voters_count # TODO!
       })
       |> Map.put(options_key, options),
       %{
         #  TODO: we should prob publish during proposal period too?
         published: DatesTimes.to_iso8601(List.first(question.voting_dates || []))
       }}
    end

    with adapter_utils when not is_nil(adapter_utils) <-
           maybe_module(Bonfire.Federate.ActivityPub.AdapterUtils),
         {:ok, params} <-
           adapter_utils.ap_build_outgoing_object(
             subject,
             verb,
             question,
             question_obj_fun
           ) do
      ap_create_or_update_activity(verb, params)
    end
  end

  defp ap_create_or_update_activity(:update, params), do: ActivityPub.update(params)
  defp ap_create_or_update_activity(_, params), do: ActivityPub.create_intransitive(params)

  @doc """
  Receives an incoming ActivityPub Question (poll) activity and creates/updates the local poll question.

  ## Parameters
  - creator: the actor creating/updating the poll
  - activity: the AP activity
  - object: the AP Question object
  """
  def ap_receive_activity(creator, activity, object, extra_opts \\ [])

  def ap_receive_activity(
        creator,
        %{data: %{"type" => type} = question_data} = activity,
        _object,
        extra_opts
      )
      when is_in(type, ["Question"]) do
    attrs =
      ap_question_attrs(question_data)
      |> put_ap_reply_to(question_data, question_data)

    # a bare `Question` with no `Create` wrapper: the activity IS the object here
    opts =
      ap_receive_opts(
        creator,
        activity,
        question_data,
        attrs,
        Keyword.put_new(extra_opts, :ap_object, activity)
      )

    create(opts)
  end

  def ap_receive_activity(
        creator,
        %{data: %{"type" => type} = activity_data} = activity,
        %{"id" => ap_id} = question_data,
        extra_opts
      )
      when is_in(type, ["Create", "Update"]) do
    attrs = ap_question_attrs(question_data)

    case type do
      "Create" ->
        attrs = put_ap_reply_to(attrs, activity_data, question_data)

        creator
        |> ap_receive_opts(activity, question_data, attrs, extra_opts)
        |> create()

      "Update" ->
        opts = ap_receive_opts(creator, activity, question_data, attrs, extra_opts)

        with {:ok, question} <-
               get_by_uri(ap_id, current_user: creator),
             # TODO: also update circles/boundaries if changed?
             {:ok, question} <-
               update_question_and_choices(creator, question, opts) do
          {:ok, question}
        end
    end
  end

  # Re-dispatches with the RAW data, which is what the clause above matches on — so the `%ActivityPub.Object{}` is carried in `extra_opts` instead, or `Acts.Federate` has nothing to tie the new question to and the group's announce of it never federates.
  def ap_receive_activity(
        creator,
        activity,
        %{data: question_data} = ap_object,
        extra_opts
      ) do
    ap_receive_activity(
      creator,
      activity,
      question_data,
      Keyword.put_new(extra_opts, :ap_object, ap_object)
    )
  end

  def update_question_and_choices(creator, %Question{} = question, opts) do
    attrs = opts[:question_attrs] || %{}

    with {:ok, question} <-
           update_question(creator, question, Map.delete(attrs, :choices), opts),
         {:ok, question} <- replace_choices(creator, question, attrs[:choices]) do
      {:ok, question}
    end
  end

  # Shared logic for mapping AP Question data to local attrs
  defp ap_question_attrs(question_data) do
    options_key = options_key_from_ap_data(question_data)

    # Map ActivityPub fields to Bonfire schema fields
    choices =
      if options_key do
        # an option given only as an id or a `Link` has no text to show
        for %{} = opt <- List.wrap(question_data[options_key]), opt["type"] != "Link" do
          %{
            post_content: %{name: opt["name"], summary: opt["summary"], html_body: opt["content"]},
            vote_count: opt["replies"]["totalItems"]
          }
        end
      else
        []
      end

    # Compose voting_dates: [start, end]
    start_time = DatesTimes.to_date_time(question_data["published"])

    end_time =
      if question_data["endTime"],
        do:
          DatesTimes.to_date_time(question_data["endTime"]) ||
            DatesTimes.to_date_time(question_data["closed"])

    %{
      post_content: %{
        name: question_data["name"],
        summary: question_data["summary"],
        html_body: question_data["content"]
      },
      voting_dates: [start_time, end_time],
      voting_format: if(options_key == "oneOf", do: "single", else: "multiple"),
      voters_count: question_data["votersCount"],
      choices: choices
    }
  end

  # an edit leaves where a poll sits in its thread as it was, so only a new poll takes its `reply_to_id` from `inReplyTo`
  defp put_ap_reply_to(attrs, activity_data, question_data) do
    {_reply_to_ap_object, thread_under_id} =
      if threads = maybe_module(Bonfire.Social.Threads),
        do: threads.ap_receive_reply_to(activity_data, question_data),
        else: {nil, nil}

    if thread_under_id, do: Map.put(attrs, :reply_to_id, thread_under_id), else: attrs
  end

  # Shared logic for boundary/circle/recipients extraction
  defp ap_receive_opts(creator, activity, question_data, attrs, extra_opts) do
    adapter_utils = maybe_module(Bonfire.Federate.ActivityPub.AdapterUtils)

    {boundary, to_circles} =
      if adapter_utils do
        is_public = adapter_utils.is_public?(activity)

        direct_recipients = adapter_utils.all_known_recipient_characters(question_data)

        adapter_utils.recipients_boundary_circles(
          direct_recipients,
          activity,
          is_public,
          question_data["interactionPolicy"]
        )
      else
        {nil, []}
      end

    [
      current_user: creator,
      to_circles: to_circles,
      boundary: boundary,
      question_attrs: attrs
    ]
    # `publish_in` names the group(s) the activity was addressed to, derived once at the ingest seam. `Bonfire.Tag.Acts.Tag` reads it through `Threads.maybe_publish_in/3` and auto-boosts whichever are categories, which is what files the poll as the group's — without it a poll sent into a group arrives as a stray poll, since a top-level Question has no `reply_to` to infer one from either.
    # `ap_object` lets `Bonfire.Social.Acts.Federate` tie that AP object to the question BEFORE the acts that relay it run, which is what makes the group's announce of it federate rather than quietly resolve to nothing.
    |> Keyword.merge(Keyword.take(extra_opts, [:publish_in, :ap_object]))
  end
end
