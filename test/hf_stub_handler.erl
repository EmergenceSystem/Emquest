-module(hf_stub_handler).
-behaviour(cowboy_handler).
-export([init/2]).

%% Minimal hf_topics `/embed' stub: tells the test process (the state) it
%% was hit and answers one fixed vector per text.
init(Req0, Notify) ->
    {ok, Body, Req1} = cowboy_req:read_body(Req0),
    #{<<"texts">> := Texts} = json:decode(Body),
    Notify ! hf_stub_hit,
    Resp = iolist_to_binary(json:encode(#{<<"embeddings">> => [[0.5, 0.25] || _ <- Texts]})),
    Req = cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>}, Resp, Req1),
    {ok, Req, Notify}.
