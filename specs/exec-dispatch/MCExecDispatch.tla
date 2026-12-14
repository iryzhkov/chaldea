-------------------------- MODULE MCExecDispatch --------------------------
(* Model-checking instance: two hosts in preference order h1, h2. *)
EXTENDS ExecDispatch

CONSTANTS h1, h2

MCOrder == <<h1, h2>>
=============================================================================
