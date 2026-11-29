-module(mock_wiki_handler).
-behaviour(cowboy_handler).
-export([init/2]).

%% Minimal MediaWiki API mock. With env `emquest:mock_wiki_slow' = true it
%% sleeps 5 s before answering.
init(Req0, State) ->
    case application:get_env(emquest, mock_wiki_slow, false) of
        true -> timer:sleep(5000);
        _ -> ok
    end,
    Qs = maps:from_list(cowboy_req:parse_qs(Req0)),
    Body = case Qs of
        #{<<"list">> := <<"search">>} ->
            #{<<"query">> => #{<<"search">> => [#{<<"title">> => <<"Tour Eiffel">>}]}};
        #{<<"prop">> := <<"extracts">>} ->
            Extract = unicode:characters_to_binary("La tour Eiffel est une tour de fer située à Paris. "
                        "La tour Eiffel mesure 324 mètres de hauteur. "
                        "La tour Eiffel a été achevée en 1889 pour l'Exposition universelle."),
            #{<<"query">> => #{<<"pages">> => #{<<"1">> =>
                #{<<"title">> => <<"Tour Eiffel">>, <<"extract">> => Extract}}}};
        _ -> #{}
    end,
    Req = cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>},
                           iolist_to_binary(json:encode(Body)), Req0),
    {ok, Req, State}.
