-module(emquest_evidence_tests).
-include_lib("eunit/include/eunit.hrl").

words_folds_and_drops_stopwords_test() ->
    ?assertEqual(lists:sort([<<"tour">>, <<"eiffel">>, <<"hauteur">>]),
                 lists:sort(emquest_evidence:words(<<"Quelle est la hauteur de la Tour Eiffel ?"/utf8>>))),
    ?assertEqual([<<"ete">>], emquest_evidence:words(<<"été"/utf8>>)).

sentences_split_test() ->
    ?assertEqual([<<"La tour mesure 330 mètres de haut."/utf8>>, <<"Elle fut construite en 1889 par Eiffel."/utf8>>],
                 emquest_evidence:sentences(<<"La tour mesure 330 mètres de haut. Elle fut construite en 1889 par Eiffel."/utf8>>)),
    ?assertEqual([], emquest_evidence:sentences(<<"== Histoire ==">>)).

title_only_item_test() ->
    [C] = emquest_evidence:candidates_from_items([#{<<"label">> => <<"Tour Eiffel">>, <<"url">> => <<"https://a.org/x">>}]),
    ?assertMatch(#{title_only := true, source := <<"a.org">>}, C).

media_items_ignored_test() ->
    ?assertEqual([], emquest_evidence:candidates_from_items(
        [#{<<"label">> => <<"Tour Eiffel">>, <<"url">> => <<"https://c.org/i.jpg">>, <<"media_type">> => <<"image">>}])).

off_topic_dropped_test() ->     %% github noise for a Grand Prix query
    Cs = cands([{<<"https://github.com/x">>, <<"rust crate for parsing">>, <<"A fast parser written in Rust for config files.">>},
                {<<"https://f1.com/lv">>, <<"Grand Prix de Las Vegas">>, <<"Le Grand Prix de Las Vegas se court sur le Strip depuis 2023.">>}]),
    E = emquest_evidence:select(<<"grand prix las vegas">>, Cs, opts()),
    ?assertEqual([<<"https://f1.com/lv">>], lists:usort([U || #{url := U} <- E])).

per_page_cap_test() ->
    Body = iolist_to_binary([[<<"Le circuit de Las Vegas compte ">>, integer_to_binary(100 + I), <<" virages rapides. ">>] || I <- lists:seq(1, 6)]),
    E = emquest_evidence:select(<<"circuit las vegas">>, cands([{<<"https://a.org/p">>, <<"Circuit">>, Body}]), opts()),
    ?assertEqual(3, length(E)).

near_duplicates_once_test() -> %% same sentence on two sites
    S = <<"Le Grand Prix de Las Vegas se court sur le Strip depuis 2023.">>,
    E = emquest_evidence:select(<<"grand prix las vegas">>,
          cands([{<<"https://a.org/1">>, <<"GP">>, S}, {<<"https://b.org/2">>, <<"GP">>, S}]), opts()),
    ?assertEqual(1, length(E)).

title_only_last_test() ->
    Cs = emquest_evidence:candidates_from_items(
        [#{<<"label">> => <<"Grand Prix de Las Vegas">>, <<"url">> => <<"https://n.org/h">>},
         #{<<"label">> => <<"GP">>, <<"url">> => <<"https://w.org/a">>,
           <<"value">> => <<"Le Grand Prix de Las Vegas a lieu en novembre sur le Strip.">>}]),
    [First | _] = emquest_evidence:select(<<"grand prix las vegas">>, Cs, opts()),
    ?assertMatch(#{url := <<"https://w.org/a">>}, First).

budget_respected_test() ->
    Cs = cands([{<<"https://s", (integer_to_binary(I))/binary, ".org">>, <<"Vegas">>,
                 <<"Le Grand Prix de Las Vegas attire ", (integer_to_binary(1000 + I))/binary, " fans venus de ", (integer_to_binary(2000 + I))/binary, " villes.">>}
                || I <- lists:seq(1, 60)]),
    E = emquest_evidence:select(<<"grand prix las vegas">>, Cs, #{budget => 100, per_page => 3, mode => lexical}),
    ?assert(lists:sum([ceil(byte_size(T) / 3.5) || #{text := T} <- E]) =< 100).

select_cuts_overlong_sentence_test() ->
    Long = iolist_to_binary([<<"Las Vegas ">> || _ <- lists:seq(1, 200)]),
    [#{text := T}] = emquest_evidence:select(<<"las vegas">>, cands([{<<"https://a.org">>, <<"LV">>, Long}]),
                                            #{budget => 50, per_page => 3, mode => lexical}),
    ?assert(ceil(byte_size(T) / 3.5) =< 50).

numbering_by_page_test() ->
    Cs = cands([{<<"https://a.org">>, <<"Vegas">>, <<"Le Grand Prix de Las Vegas a lieu la nuit. Le Grand Prix de Las Vegas longe le Strip.">>},
                {<<"https://b.org">>, <<"Vegas">>, <<"Le Grand Prix de Las Vegas est revenu en 2023.">>}]),
    E = emquest_evidence:select(<<"grand prix las vegas">>, Cs, opts()),
    ?assertEqual(lists:usort([{U, N} || #{url := U, n := N} <- E]), [{<<"https://a.org">>, 1}, {<<"https://b.org">>, 2}]).

select_empty_subject_test() ->
    ?assertEqual([], emquest_evidence:select(<<"c'est quoi ?">>, cands([{<<"https://a.org">>, <<"X">>, <<"Une phrase sans rapport du tout ici.">>}]), opts())).

encoder_error_falls_back_test() ->
    Cs = cands([{<<"https://f1.com/lv">>, <<"Grand Prix">>, <<"Le Grand Prix de Las Vegas se court sur le Strip depuis 2023.">>}]),
    ?assertMatch([_], emquest_evidence:select(<<"grand prix las vegas">>, Cs,
                     #{budget => 450, per_page => 3, mode => {encoder, fun(_) -> error end}})).

to_json_test() ->
    [J] = emquest_evidence:to_json([#{n => 1, text => <<"t">>, url => <<"u">>, title => <<"ti">>, source => <<"s">>}]),
    ?assertEqual(#{<<"n">> => 1, <<"text">> => <<"t">>, <<"url">> => <<"u">>, <<"title">> => <<"ti">>, <<"source">> => <<"s">>}, J).

encoder_pool_capped_and_vectors_rank_test() ->
    Cs = cands([{<<"https://s", (integer_to_binary(I))/binary, ".org">>, <<"Vegas">>,
                 <<"Le Grand Prix de Las Vegas attire ", (integer_to_binary(1000 + I))/binary, " fans venus de ", (integer_to_binary(2000 + I))/binary, " villes.">>}
                || I <- lists:seq(1, 60)]),
    Me = self(),
    %% the query and the 30th candidate text share a vector; others are orthogonal-ish
    Enc = fun([_Q | Texts]) ->
              Me ! {encoded, length(Texts) + 1},
              Vecs = [case binary:match(T, <<"1030">>) of
                          nomatch -> [0.1, 1.0];
                          _ -> [1.0, 0.0]
                      end || T <- Texts],
              {ok, [[1.0, 0.0] | Vecs]}
          end,
    [First | _] = emquest_evidence:select(<<"grand prix las vegas">>, Cs,
                     #{budget => 450, per_page => 3, mode => {encoder, Enc}}),
    receive {encoded, N} -> ?assert(N =< 41) after 0 -> ?assert(false) end,
    ?assertMatch(#{url := <<"https://s30.org">>}, First).

encoder_receives_unmatched_wiki_sentences_test() ->
    %% item and Wikipedia positions overlap (0..): wiki sentences sharing no
    %% word with the query must still reach the encoder
    Items = cands([{<<"https://a.org">>, <<"Vegas">>, <<"Le Grand Prix de Las Vegas se court sur le Strip depuis 2023.">>}]),
    Wiki = [#{text => <<"Cette ville du Nevada accueille ", (integer_to_binary(100 + I))/binary, " millions de touristes.">>,
              title => <<"Ville">>, url => <<"https://fr.wikipedia.org/wiki/Ville">>,
              source => <<"wikipedia">>, title_only => false, pos => I}
            || I <- lists:seq(0, 8)],
    Me = self(),
    %% query on axis 0; each candidate 0.5 on axis 0 and 0.866 on its own axis
    Enc = fun(Ts) ->
              Me ! {encoded, Ts},
              N = length(Ts),
              Vec = fun(0) -> [1.0 | lists:duplicate(N - 1, 0.0)];
                       (K) -> [0.5 | [case J of K -> 0.866; _ -> 0.0 end || J <- lists:seq(1, N - 1)]]
                    end,
              {ok, [Vec(K) || K <- lists:seq(0, N - 1)]}
          end,
    Out = emquest_evidence:select(<<"grand prix las vegas">>, Items ++ Wiki,
                                  #{budget => 450, per_page => 10, mode => {encoder, Enc}}),
    receive {encoded, Texts} ->
        %% query + 1 lexical item + the 8 wiki sentences past the lead (1)
        ?assertEqual(10, length(Texts))
    after 0 -> ?assert(false) end,
    ?assertEqual(9, length([1 || #{source := <<"wikipedia">>} <- Out])).

wiki_lead_first_test() ->
    Items = cands([{<<"https://a.org">>, <<"Vegas">>, <<"Le Grand Prix de Las Vegas se court sur le Strip depuis 2023.">>}]),
    Wiki = [wiki(0, <<"Une ville du Nevada connue pour ses casinos.">>)],
    E = emquest_evidence:select(<<"grand prix las vegas">>, Items ++ Wiki, opts()),
    ?assertMatch([#{n := 1, source := <<"wikipedia">>}, #{n := 2, url := <<"https://a.org">>}], E).

wiki_lead_kept_with_score_zero_test() ->
    Wiki = [wiki(0, <<"Une ville du Nevada connue pour ses casinos.">>)],
    ?assertMatch([#{source := <<"wikipedia">>}], emquest_evidence:select(<<"grand prix las vegas">>, Wiki, opts())).

wiki_lead_is_one_sentence_test() ->
    %% only the opening is kept whatever its score; the rest must match
    Answer = wiki(7, <<"Le grand prix de Las Vegas se court en novembre.">>),
    E = emquest_evidence:select(<<"grand prix las vegas">>, wiki_sentences(7) ++ [Answer], opts()),
    ?assertEqual([wiki_text(0), maps:get(text, Answer)], [T || #{text := T} <- E]).

wiki_lead_budget_test() ->
    E = emquest_evidence:select(<<"grand prix las vegas">>, wiki_sentences(6),
                                #{budget => 20, per_page => 3, mode => lexical}),
    ?assert(length(E) < 6),
    ?assert(lists:sum([ceil(byte_size(T) / 3.5) || #{text := T} <- E]) =< 20).

null_and_empty_media_type_are_text_test() ->
    Items = [#{<<"label">> => <<"A title">>, <<"url">> => <<"https://a.org/1">>, <<"media_type">> => null},
             #{<<"label">> => <<"B title">>, <<"url">> => <<"https://b.org/1">>, <<"media_type">> => <<>>}],
    ?assertEqual(2, length(emquest_evidence:candidates_from_items(Items))).

%% helpers
opts() -> #{budget => 450, per_page => 3, mode => lexical}.
cands(Triples) ->
    emquest_evidence:candidates_from_items(
        [#{<<"url">> => U, <<"label">> => T, <<"value">> => B} || {U, T, B} <- Triples]).
wiki(Pos, Text) ->
    #{text => Text, title => <<"Ville">>, url => <<"https://fr.wikipedia.org/wiki/Ville">>,
      source => <<"wikipedia">>, title_only => false, pos => Pos}.
wiki_text(I) ->
    <<"Phrase numero ", (integer_to_binary(1000 + I * 13))/binary, " sur la ville du Nevada.">>.
wiki_sentences(N) -> [wiki(I, wiki_text(I)) || I <- lists:seq(0, N - 1)].
