-module(emquest_wiki_tests).
-include_lib("eunit/include/eunit.hrl").

arts(Titles) -> [{T, <<>>} || T <- Titles].
rank(A, B, Close) -> emquest_wiki:rank_articles(arts(A), arts(B), {close, Close}).

rank_by_meaning_test() ->
    %% first in both searches, but further from the question
    ?assertEqual([<<"B">>, <<"A">>],
        rank([<<"A">>, <<"B">>, <<"C">>], [<<"B">>, <<"A">>], #{<<"A">> => 0.5, <<"B">> => 0.8, <<"C">> => 0.6})).
rank_drops_off_topic_test() ->
    ?assertEqual([<<"A">>], rank([<<"A">>, <<"B">>], [<<"A">>], #{<<"A">> => 0.5, <<"B">> => 0.2})),
    ?assertEqual([], rank([<<"A">>], [], #{<<"A">> => 0.1})),
    ?assertEqual([], rank([], [], #{})).
rank_puts_works_last_test() ->
    Film = <<"Lune (film, 1950)">>,
    ?assertEqual([<<"Lune">>, Film], rank([Film, <<"Lune">>], [Film], #{Film => 0.9, <<"Lune">> => 0.5})).
rank_without_encoder_test() ->
    Rank = fun(A, B, S) -> emquest_wiki:rank_articles(arts(A), arts(B), {subject, S}) end,
    ?assertEqual([<<"Pont du Gard">>],
        Rank([<<"Rome">>, <<"Pont du Gard">>], [<<"Pont du Gard">>], [<<"pont">>, <<"gard">>])),
    %% "histoire" does not name a subject
    ?assertEqual([], Rank([<<"Histoire de Rome">>], [], [<<"histoire">>, <<"londre">>])).
parse_search_test() ->
    Body = fun(T) -> iolist_to_binary(json:encode(T)) end,
    ?assertEqual([{<<"A">>, <<"Intro.">>}, {<<"B">>, <<>>}],
        emquest_wiki:parse_search(Body(#{query => #{pages => #{
            <<"7">> => #{title => <<"B">>, index => 3},
            <<"8">> => #{title => <<"D">>, index => 2, pageprops => #{disambiguation => <<>>}},
            <<"9">> => #{title => <<"A">>, index => 1, extract => <<"Intro.">>}}}}))),
    ?assertEqual(busy, emquest_wiki:parse_search(Body(#{error => #{code => <<"cirrussearch-too-busy-error">>}}))),
    ?assertEqual([], emquest_wiki:parse_search(Body(#{batchcomplete => <<>>}))),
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
    Self = self(),
    {Ref, Pid} = emquest_wiki:start_with(fun() -> receive go -> [#{}] end end),
    ?assertEqual([], emquest_wiki:await({Ref, Pid}, erlang:monotonic_time(millisecond) + 20)),
    %% the worker is killed at the timeout
    MRef = erlang:monitor(process, Pid),
    receive {'DOWN', MRef, _, _, _} -> ok after 1000 -> error(worker_alive) end,
    Pid ! go,
    Self ! sync,
    receive sync -> ok end,
    ?assertEqual({messages, []}, process_info(self(), messages)).

remaining_test() ->
    ?assertEqual(500, emquest_wiki:remaining(1500, 1000)),
    ?assertEqual(1, emquest_wiki:remaining(1000, 1000)),
    ?assertEqual(1, emquest_wiki:remaining(1000, 2000)).

search_terms_keep_unstemmed_test() ->
    Terms = emquest_wiki:search_terms(<<"Quelle est l'histoire de Londres ?"/utf8>>),
    ?assertEqual([<<"histoire">>, <<"londres">>], Terms),
    ?assertEqual([<<"\x{e9}t\x{e9}"/utf8>>], emquest_wiki:search_terms(<<"\x{c9}t\x{e9}"/utf8>>)).

await_expired_deadline_test() ->
    Ref = emquest_wiki:start_with(fun() -> [#{}] end),
    {Alias, _} = Ref,
    receive {wiki, Alias, _} = M -> self() ! M after 1000 -> error(no_answer) end,
    %% the answer already arrived: an expired deadline still takes it
    ?assertEqual([#{}], emquest_wiki:await(Ref, erlang:monotonic_time(millisecond) - 5)),
    ?assertEqual({messages, []}, process_info(self(), messages)).

article_url_test() ->
    ?assertEqual(<<"https://fr.wikipedia.org/wiki/Pont_du_Gard">>, emquest_wiki:article_url(<<"Pont du Gard">>)),
    ?assertEqual(<<"https://fr.wikipedia.org/wiki/N%C3%A9m_r%C3%A1n">>, emquest_wiki:article_url(<<"N\x{e9}m r\x{e1}n"/utf8>>)).
