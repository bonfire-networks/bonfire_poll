if Application.compile_env(:bonfire_api_graphql, :modularity) != :disabled and
     Code.ensure_loaded?(Absinthe.Schema.Notation) do
  defmodule Bonfire.Poll.API.GraphQL do
    use Absinthe.Schema.Notation
    use Absinthe.Relay.Schema.Notation, :modern

    use Bonfire.Common.E
    import Bonfire.Poll
    import Untangle

    alias Absinthe.Resolution.Helpers
    alias Bonfire.API.GraphQL
    alias Bonfire.API.GraphQL.Pagination
    alias Bonfire.Common.Utils
    alias Bonfire.Common.Types
    alias Bonfire.Poll.Question
    alias Bonfire.Poll.Questions
    alias Bonfire.Poll.Votes

    # import_types(Absinthe.Type.Custom)

    object :poll do
      field(:id, :id)
      field(:post_content, :post_content)

      field :choices, list_of(:choice) do
        # Load choices here because only the poll resolver has both poll and choice context.
        resolve(
          with_vote_state(
            fn poll, state, choices, user ->
              {:ok,
               enrich_choice_results(choices, poll, state, results_visible?(poll, state, user))}
            end,
            choices: true
          )
        )
      end

      field(:activity, :activity)

      @desc "The poll's author."
      field :creator, :any_character do
        resolve(fn parent, args, info ->
          if graphql = Bonfire.Common.Extend.maybe_module(Bonfire.Social.API.GraphQL),
            do: graphql.resolve_creator(parent, args, info),
            else: {:ok, nil}
        end)
      end

      # what the viewer did to this object (`:object_interactions`)
      import_fields(:object_interactions)

      field :proposals_open_at, :datetime do
        resolve(fn poll, _, _ ->
          {:ok, (poll.proposal_dates || []) |> List.first()}
        end)
      end

      field :proposals_close_at, :datetime do
        resolve(fn poll, _, _ ->
          {:ok, poll.proposal_dates |> Questions.end_date()}
        end)
      end

      field :voting_open_at, :datetime do
        resolve(fn poll, _, _ ->
          {:ok, (poll.voting_dates || []) |> List.first()}
        end)
      end

      field :voting_close_at, :datetime do
        resolve(fn poll, _, _ ->
          {:ok, poll.voting_dates |> Questions.end_date()}
        end)
      end

      field :votes_count, :integer do
        # every vote on THIS poll: `counts_for_questions/1` counted the same join, which the histogram groups by choice and weight
        resolve(
          with_vote_state(fn _poll, state, _, _ ->
            {:ok,
             state.score_histogram_by_choice_id
             |> Enum.flat_map(fn {_choice_id, histogram} -> Map.values(histogram) end)
             |> Enum.sum()}
          end)
        )
      end

      field :voters_count, :integer do
        # Distinct voters for THIS poll (read model), not globally.
        resolve(with_vote_state(fn _poll, state, _, _ -> {:ok, state.voter_count} end))
      end

      field :voted, :boolean do
        # Unauthenticated requests have no current_user and should resolve false.
        resolve(
          with_vote_state(fn _poll, state, _, _ -> {:ok, map_size(state.my_vote_weights) > 0} end)
        )
      end

      field :own_votes, list_of(:choice) do
        resolve(
          with_vote_state(
            fn poll, state, choices, user ->
              {:ok,
               choices
               |> Enum.filter(&Map.has_key?(state.my_vote_weights, &1.id))
               |> enrich_choice_results(poll, state, results_visible?(poll, state, user))}
            end,
            choices: true
          )
        )
      end

      field :voting_format, :string
    end

    connection(node_type: :poll)

    object :choice do
      field(:id, :id)
      field(:post_content, :post_content)

      # Enriched by the poll choices resolver, where result visibility is known.
      field(:votes_result_total, :integer)
      # Kept for schema/fragment compatibility; not currently populated.
      field(:votes_result_average, :integer)
    end

    object :score do
      field(:weight, :string)
      field(:icon, :string)
      field(:name, :string)
      field(:summary, :string)
    end

    input_object :poll_filters do
      field(:id, :id)
    end

    input_object :vote_input do
      field(:choice_id, :id)
      field(:weight, :string)
    end

    object :poll_queries do
      @desc "Get all polls"
      # field :polls, list_of(:poll) do
      #   resolve(&list_polls/3)
      # end
      connection field :polls, node_type: :poll do
        # Bound query cost by requested page size so an abusive `first:`/`last:` is rejected
        # before resolution (on the public endpoint where complexity analysis is enabled).
        complexity(fn args, child -> (args[:first] || args[:last] || 20) * child + 1 end)
        resolve(&list_polls/3)
      end

      @desc "Get a poll"
      field :poll, :poll do
        arg(:filter, :poll_filters)
        resolve(&get_poll/3)
      end

      @desc "List default possible scores"
      field :default_scores, list_of(:score) do
        resolve(&list_scores/3)
      end
    end

    object :poll_mutations do
      field :create_poll, :poll do
        arg(:voting_format, :string)

        arg(:post_content, non_null(:post_content_input))

        arg(:choices, list_of(:post_content_input))

        arg(:reply_to, :id)
        arg(:boundary, :string)
        arg(:to_circles, list_of(:id))
        # Publish the poll into this group/topic (category) id — like createPost.
        arg(:context_id, :id)
        # Without a voting window the poll has nil voting_dates and cannot be voted on.
        arg(:duration_hours, :integer)
        arg(:duration_seconds, :integer)
        arg(:to_boundaries, list_of(:string))

        resolve(&create_poll/2)
      end

      field :vote, :activity do
        arg(:poll_id, non_null(:string))
        arg(:votes, list_of(:vote_input))
        arg(:allow_revoting, :boolean, default_value: true)

        resolve(&vote/2)
      end
    end

    # the viewer's vote state, and the choices when asked, batched per request (`:poll_vote_state`, `VoteStateDataloader`); preloaded choices are used as they are
    defp with_vote_state(fun, opts \\ []) do
      fn poll, _args, %{context: %{loader: loader}} = info ->
        user = GraphQL.current_user(info)
        key = %{question_id: poll.id, user_id: Types.uid(user)}
        choices = if opts[:choices], do: preloaded_choices(poll), else: []

        loader
        |> Dataloader.load(:poll_vote_state, :vote_state, key)
        |> maybe_load_choices(choices, poll.id)
        |> Helpers.on_load(fn loader ->
          state =
            Dataloader.get(loader, :poll_vote_state, :vote_state, key) ||
              Votes.empty_preview_vote_state()

          choices = choices || Dataloader.get(loader, :poll_vote_state, :choices, poll.id) || []
          fun.(poll, state, choices, user)
        end)
      end
    end

    defp maybe_load_choices(loader, nil, poll_id),
      do: Dataloader.load(loader, :poll_vote_state, :choices, poll_id)

    defp maybe_load_choices(loader, _choices, _poll_id), do: loader

    defp preloaded_choices(%{choices: choices}) when is_list(choices), do: choices
    defp preloaded_choices(_), do: nil

    defp results_visible?(poll, state, user) do
      Votes.results_visible?(nil, poll,
        current_user: user,
        viewer_voted?: map_size(state.my_vote_weights) > 0
      )
    end

    defp enrich_choice_results(choices, poll, vote_state, true) do
      Enum.map(choices, fn choice ->
        histogram = Map.get(vote_state.score_histogram_by_choice_id, choice.id, %{})
        total = choice_result_total(histogram, poll)

        choice
        |> Map.put(:votes_result_total, total)
        |> Map.put(:votes_result_average, choice_result_average(histogram, poll, total))
      end)
    end

    defp enrich_choice_results(choices, _poll, _vote_state, _visible) do
      Enum.map(choices, fn choice ->
        choice
        |> Map.put(:votes_result_total, nil)
        |> Map.put(:votes_result_average, nil)
      end)
    end

    # Mirrors the web preview's consent net: positives add as-is, negatives are
    # scaled by weighting, and Block/veto is handled separately from the score.
    defp choice_result_total(histogram, %{voting_format: "weighted_multiple"} = poll) do
      weighting = e(poll, :weighting, 1) || 1

      histogram
      |> Enum.reduce(0, fn
        {nil, _count}, acc -> acc
        {weight, count}, acc when weight < 0 -> acc + weight * weighting * count
        {weight, count}, acc -> acc + weight * count
      end)
      |> max(0)
    end

    defp choice_result_total(histogram, _poll) do
      histogram
      |> Map.values()
      |> Enum.sum()
    end

    defp choice_result_average(histogram, %{voting_format: "weighted_multiple"}, total) do
      reactions_count =
        histogram
        |> Enum.reject(fn {weight, _count} -> is_nil(weight) end)
        |> Enum.map(fn {_weight, count} -> count end)
        |> Enum.sum()

      Votes.calculate_average_base_score(total, reactions_count)
    end

    defp choice_result_average(_histogram, _poll, _total), do: nil

    # def list_polls(_parent, args, info) do
    #   {:ok,
    #    Questions.list_paginated(Map.to_list(args), GraphQL.current_user(info)) |> prepare_list()}
    # end
    def list_polls(_parent, args, info) do
      {pagination_args, filters} =
        Pagination.pagination_args_filter(args)

      Questions.list_paginated(filters,
        current_user: GraphQL.current_user(info),
        pagination: pagination_args
      )
      |> Pagination.connection_paginate(pagination_args)
    end

    def list_scores(_, _, _) do
      {:ok,
       Bonfire.Poll.Votes.scores()
       |> Enum.map(fn {i, name, icon, summary} ->
         %{weight: i, name: name, icon: icon, summary: summary}
       end)}
    end

    def get_poll(_parent, %{filter: %{id: id}} = _args, info) do
      with {:ok, id} <- cast_question_id(id) do
        Questions.read(id, GraphQL.current_user(info))
      else
        _ -> {:error, "Poll not found"}
      end
    end

    defp cast_question_id(id) when is_binary(id),
      do: Ecto.Type.cast(Question.__schema__(:type, :id), id)

    defp cast_question_id(_), do: :error

    defp create_poll(args, info) do
      current_user = GraphQL.current_user(info)

      if current_user do
        with :ok <- validate_poll_choices(args[:choices]) do
          case args[:duration_seconds] || (args[:duration_hours] || 72) * 3600 do
            seconds when is_integer(seconds) and seconds > 0 ->
              now = DateTime.utc_now()

              question_attrs =
                args
                |> Map.put(:voting_dates, [now, DateTime.add(now, seconds, :second)])
                |> Map.put(:reply_to_id, args[:reply_to])

              opts = [
                current_user: current_user,
                question_attrs: question_attrs
              ]

              opts =
                [:boundary, :to_boundaries, :to_circles, :context_id]
                |> Enum.reduce(opts, fn key, opts ->
                  if is_nil(args[key]), do: opts, else: Keyword.put(opts, key, args[key])
                end)

              Questions.create(opts)

            _ ->
              {:error,
               %Bonfire.Fail{
                 code: :invalid_argument,
                 message: "Poll duration must be a positive integer",
                 status: 422
               }}
          end
        end
      else
        {:error, "Not authenticated"}
      end
    end

    defp validate_poll_choices(choices) do
      case choices |> List.wrap() |> Enum.reject(&poll_choice_empty?/1) do
        [] -> {:error, "At least one poll choice is required"}
        _ -> :ok
      end
    end

    defp poll_choice_empty?(%{} = choice) do
      name =
        e(choice, :name, nil) ||
          e(choice, "name", nil) ||
          e(choice, :post_content, :name, nil) ||
          e(choice, :post_content, "name", nil) ||
          e(choice, "post_content", "name", nil) ||
          e(choice, "post_content", :name, nil)

      is_nil(name) or String.trim(to_string(name)) == ""
    end

    defp poll_choice_empty?(_), do: true

    defp vote(%{poll_id: question} = args, info) do
      current_user = GraphQL.current_user(info)

      if not is_nil(current_user) do
        votes = args |> Map.get(:votes, []) |> List.wrap()

        if votes == [] do
          {:error, "At least one vote is required"}
        else
          with :ok <- allow_vote(question, current_user, args),
               {:ok, f} <-
                 Votes.vote(
                   current_user,
                   question,
                   Enum.map(votes, &vote_input!/1)
                 ) do
            {:ok, e(f, :activity, nil) || f}
          else
            {:error, reason} when is_binary(reason) ->
              {:error, %Bonfire.Fail{code: :invalid_argument, message: reason, status: 422}}

            other ->
              other
          end
        end
      else
        raise(Bonfire.Fail.Auth, :needs_login)
      end
    end

    defp allow_vote(question_id, current_user, %{allow_revoting: false}) do
      if MapSet.member?(Votes.voted_question_ids(current_user, [question_id]), question_id) do
        {:error,
         %Bonfire.Fail{
           code: :invalid_argument,
           message: "You have already voted on this poll",
           status: 422
         }}
      else
        :ok
      end
    end

    defp allow_vote(_question_id, _current_user, _args), do: :ok

    defp vote_input!(%{choice_id: nil} = other) do
      error(other, "invalid input")
      raise Bonfire.Fail, :invalid_argument
    end

    defp vote_input!(%{choice_id: _choice_id, weight: weight} = map) when not is_nil(weight),
      do: map

    defp vote_input!(%{choice_id: _choice_id} = map), do: Map.put(map, :weight, 1)

    defp vote_input!(other) do
      error(other, "invalid input")
      raise Bonfire.Fail, :invalid_argument
    end
  end
else
  IO.warn("Skip GraphQL API")
end
