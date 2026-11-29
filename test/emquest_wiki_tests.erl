-module(emquest_wiki_tests).
-include_lib("eunit/include/eunit.hrl").

best_article_prefers_main_test() ->
    ?assertEqual({ok, <<"Pont du Gard">>},
        emquest_wiki:best_article([<<"Le Pont du Gard (Hubert Robert)">>, <<"Pont du Gard">>],
                                  [<<"pont">>, <<"gard">>])).
best_article_ignores_histoire_test() ->
    ?assertEqual({ok, <<"Londres">>},
        emquest_wiki:best_article([<<"Histoire de Londres">>, <<"Londres">>],
                                  [<<"histoire">>, <<"londre">>])).
best_article_requires_a_subject_word_test() ->
    ?assertEqual(none, emquest_wiki:best_article([<<"Liste des ponts">>], [<<"gard">>])).
best_article_prefers_more_words_test() ->
    ?assertEqual({ok, <<"Tour Eiffel">>},
        emquest_wiki:best_article([<<"Eiffel">>, <<"Tour Eiffel">>], [<<"tour">>, <<"eiffel">>])).
best_article_ties_by_search_order_test() ->
    ?assertEqual({ok, <<"Pont A">>},
        emquest_wiki:best_article([<<"Pont A">>, <<"Pont B">>], [<<"pont">>])).
parse_search_test() ->
    ?assertEqual([<<"A">>, <<"B">>],
        emquest_wiki:parse_search(<<"{\"query\":{\"search\":[{\"title\":\"A\"},{\"title\":\"B\"}]}}">>)),
    ?assertEqual([], emquest_wiki:parse_search(<<"not json">>)).
parse_extract_test() ->
    ?assertEqual(<<"Texte.">>,
        emquest_wiki:parse_extract(<<"{\"query\":{\"pages\":{\"12\":{\"extract\":\"Texte.\"}}}}">>)),
    ?assertEqual(<<>>, emquest_wiki:parse_extract(<<"{}">>)).
await_disabled_test() ->
    ?assertEqual([], emquest_wiki:await(disabled, erlang:monotonic_time(millisecond) + 10)).

await_returns_candidates_test() ->
    Cand = #{text => <<"t">>, title => <<"T">>, url => <<"u">>, source => <<"wikipedia">>,
             title_only => false, pos => 0},
    Ref = emquest_wiki:start_with(fun() -> [Cand] end),
    ?assertEqual([Cand], emquest_wiki:await(Ref, erlang:monotonic_time(millisecond) + 1000)).

await_late_reply_leaves_no_message_test() ->
    Ref = emquest_wiki:start_with(fun() -> timer:sleep(150), [#{}] end),
    ?assertEqual([], emquest_wiki:await(Ref, erlang:monotonic_time(millisecond) + 20)),
    timer:sleep(300),
    ?assertEqual({messages, []}, process_info(self(), messages)).

await_expired_deadline_test() ->
    Ref = emquest_wiki:start_with(fun() -> [#{}] end),
    timer:sleep(50),
    %% the answer already arrived: an expired deadline still takes it
    ?assertEqual([#{}], emquest_wiki:await(Ref, erlang:monotonic_time(millisecond) - 5)),
    ?assertEqual({messages, []}, process_info(self(), messages)).

article_url_test() ->
    ?assertEqual(<<"https://fr.wikipedia.org/wiki/Pont_du_Gard">>, emquest_wiki:article_url(<<"Pont du Gard">>)),
    ?assertEqual(<<"https://fr.wikipedia.org/wiki/N%C3%A9m_r%C3%A1n">>, emquest_wiki:article_url(<<"Ném rán"/utf8>>)).
