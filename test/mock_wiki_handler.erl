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
    Busy = application:get_env(emquest, mock_wiki_busy, 0),
    Body = case Qs of
        #{<<"generator">> := <<"search">>} when Busy > 0 ->
            application:set_env(emquest, mock_wiki_busy, Busy - 1),
            #{<<"error">> => #{<<"code">> => <<"cirrussearch-too-busy-error">>}};
        #{<<"generator">> := <<"search">>, <<"gsrsearch">> := <<"soleil", _/binary>>} ->
            #{<<"query">> => #{<<"pages">> => #{
                <<"1">> => #{<<"title">> => <<"Soleil">>, <<"index">> => 1, <<"extract">> => <<"Une étoile parmi d'autres."/utf8>>},
                <<"2">> => #{<<"title">> => <<"Vitesse">>, <<"index">> => 2, <<"extract">> => <<"La lumière voyage vite."/utf8>>},
                <<"3">> => #{<<"title">> => <<"Hors sujet">>, <<"index">> => 3}}}};
        #{<<"titles">> := <<"Soleil">>} -> page(<<"Le Soleil est une étoile."/utf8>>);
        #{<<"titles">> := <<"Vitesse">>} -> page(<<"La lumière met huit minutes. Elle vient du Soleil."/utf8>>);
        #{<<"generator">> := <<"search">>} ->
            #{<<"query">> => #{<<"pages">> => #{<<"1">> =>
                #{<<"title">> => <<"Tour Eiffel">>, <<"index">> => 1,
                  <<"extract">> => <<"La tour Eiffel est une tour de fer.">>}}}};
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

page(Extract) -> #{<<"query">> => #{<<"pages">> => #{<<"1">> => #{<<"extract">> => Extract}}}}.
