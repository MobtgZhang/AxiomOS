with Ada.Text_IO;
with AxiomOS.Types; use AxiomOS.Types;
with AxiomOS.Scheduler.EEVDF;
package body Test_EEVDF is
   use AxiomOS;
   use AxiomOS.Scheduler.EEVDF;
   use type U64, U32, I64, Entity_Id;

   procedure Run is
      State : Manager;
      A, B, C : Entity_Id;
      S : Status;
   begin
      Initialize (State);
      Pick (State, A, S);
      pragma Assert (S = Not_Found and A = No_Entity);

      --  Heavier weight: slower virtual clock, earlier deadline, so it is
      --  picked first.
      Enqueue (State, 1024, 3, A, S);
      pragma Assert (S = Success and A /= No_Entity);
      Enqueue (State, 512, 3, B, S);
      pragma Assert (S = Success);
      Enqueue (State, 0, 3, C, S);
      pragma Assert (S = Invalid_Argument); -- zero weight refused
      pragma Assert (Count (State) = 2);
      Pick (State, A, S);
      pragma Assert (S = Success);
      pragma Assert (Lag (State, A) = 0);

      --  Three ticks exhaust the round; the entity yields.
      Tick (State);
      Tick (State);
      Tick (State);
      pragma Assert (Lag (State, A) = 0);
      Pick (State, B, S);
      pragma Assert (S = Success and B /= A);
      --  B waited three ticks while A ran, so it is owed three ticks of
      --  virtual time; running does not change its lag until it yields.
      pragma Assert (Lag (State, B) = 3);
      Tick (State);
      pragma Assert (Lag (State, B) = 3);
      Tick (State);
      Tick (State);
      Pick (State, A, S);
      pragma Assert (S = Success and A /= B);
      pragma Assert (Lag (State, A) > 0); -- it was starved, now owed

      --  Removal of a queued entity invalidates its id.
      Remove (State, B, S);
      pragma Assert (S = Success);
      Remove (State, B, S);
      pragma Assert (S = Bad_Handle);

      --  Latency-sensitive preemption: a newly eligible entity with an
      --  earlier virtual deadline displaces the running one mid-round.
      Initialize (State);
      Enqueue (State, 1024, 3, A, S);
      Pick (State, A, S);
      pragma Assert (S = Success);
      Tick (State);
      Enqueue (State, 1024, 1, C, S);
      pragma Assert (S = Success);
      Pick (State, C, S);
      pragma Assert (S = Success and C /= A);
      Pick (State, C, S);
      pragma Assert (S = Success and C /= A); -- still the same round
      Tick (State);
      Pick (State, C, S);
      pragma Assert (S = Success); -- C's round ended; it earns another
      Tick (State);
      Pick (State, A, S);
      pragma Assert (S = Success and A /= C); -- deadline tie: A waited less
      Remove (State, A, S);
      pragma Assert (S = Success);
      Enqueue (State, 1024, 1, A, S, Credit => 2);
      pragma Assert (S = Success and then Lag (State, A) = 2);
      Initialize (State);
      Enqueue (State, 1024, 1, A, S, Credit => 2);
      pragma Assert (S = Success and then Lag (State, A) = 0);
      Pick (State, A, S);
      pragma Assert (S = Success);
      Ada.Text_IO.Put_Line
        ("PASS EEVDF: weights, deadlines, yield, stale ids, preemption, admission credit");
   end Run;
end Test_EEVDF;
