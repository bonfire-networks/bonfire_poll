defmodule Bonfire.Poll.Fake do
  def fake_question(attrs \\ %{}, opts \\ []) do
    # Voting-only default; tests wanting proposal phase pass `:proposal_dates`.
    default = %{
      post_content: %{name: Faker.Lorem.sentence()},
      voting_format: "single",
      voting_dates: [
        DateTime.utc_now(),
        DateTime.utc_now() |> DateTime.add(3600, :second)
      ]
    }

    opts =
      Keyword.merge(
        [
          question_attrs: Map.merge(default, attrs),
          current_user:
            opts[:current_user] ||
              Bonfire.Common.Extend.maybe_module(Bonfire.Me.Fake).fake_user!(),
          boundary: opts[:boundary] || "public"
        ],
        opts
      )

    Bonfire.Poll.Questions.create(opts)
  end

  def fake_choice(for_question, attrs \\ %{}, opts \\ []) do
    Bonfire.Poll.Choices.simple_create_and_put(
      opts[:index],
      Map.merge(fake_choice_attrs(), attrs),
      for_question,
      opts
    )
  end

  def fake_choice_attrs(attrs \\ %{}) do
    Map.merge(
      %{
        name: Faker.Lorem.word(),
        summary: Faker.Lorem.sentence(),
        html_body: Faker.Lorem.paragraph()
      },
      attrs
    )
  end

  def fake_question_with_choices(question_attrs \\ %{}, choices_attrs_list \\ nil, opts \\ []) do
    question_attrs =
      Map.merge(question_attrs, %{
        choices: choices_attrs_list || [fake_choice_attrs(), fake_choice_attrs()]
      })

    fake_question(question_attrs, opts)
  end
end
