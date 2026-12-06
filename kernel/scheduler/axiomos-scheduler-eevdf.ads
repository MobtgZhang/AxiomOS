--  M4 of ADR-0002: EEVDF fair scheduling class.
--
--  Earliest Eligible Virtual Deadline First, the fair class Linux adopted
--  in 6.6. Each entity carries a weight w and a virtual runtime v that
--  advances at 1024/w per real tick, so weight is the only fairness input.
--  An entity is eligible while its lag (clock minus v) is non-negative;
--  its virtual deadline is d = v + ceil(slice * 1024 / w). Pick selects the
--  eligible entity with the earliest (d, v). Heavier entities run more and
--  get earlier deadlines: fairness and latency sensitivity both fall out of
--  the same formula, with none of CFS's latency-nice machinery.
--  This package is the policy core; the per-core run queues and the timer
--  hook that drives Tick integrate in the scheduler rework.
with AxiomOS.Types; use AxiomOS.Types;
package AxiomOS.Scheduler.EEVDF with Preelaborate is
   Max_Entities : constant := 144;
   Weight_Unit : constant := 1024; --  weight of a default entity
   Default_Slice : constant := 3;  --  ticks of budget per deadline

   type Entity_Id is new U64;
   No_Entity : constant Entity_Id := 0;

   type Entity_State is (Empty, Queued, Running);
   type Entity is record
      State : Entity_State := Empty;
      Generation : U32 := 1;
      Weight : U32 := Weight_Unit;
      Virtual_Runtime : U64 := 0;
      Slice : U32 := Default_Slice;
      --  Frozen virtual deadline of the current round; Tick yields once
      --  the virtual runtime reaches it.
      Round_End : U64 := 0;
   end record;
   type Entity_Array is array (Positive range 1 .. Max_Entities) of Entity;
   type Manager is limited record
      Entries : Entity_Array;
      Clock : U64 := 0;   --  current virtual time
      Last : Entity_Id := No_Entity;
      Occupied : Natural range 0 .. Max_Entities := 0;
   end record;

   procedure Initialize (State : in out Manager);
   --  Enqueue with a positive weight; returns the generational entity id.
   procedure Enqueue (State : in out Manager; Weight, Slice : U32;
                      Id : out Entity_Id; Result : out Status; Credit : U64 := 0);
   procedure Remove (State : in out Manager; Id : Entity_Id;
                     Result : out Status);
   --  Advance the virtual clock by one tick worth of real time and account
   --  the running entity (its v moves at 1024/w per tick). When the running
   --  entity exhausts its deadline it stops running and becomes queued
   --  again, so the next Pick can replace it.
   procedure Tick (State : in out Manager);
   --  Select the eligible entity with the earliest virtual deadline.
   --  Not_Found when nothing is eligible; Would_Block when entities exist
   --  but all are ahead of the clock (lag < 0).
   procedure Pick (State : in out Manager; Id : out Entity_Id;
                   Result : out Status; Yield_Running : Boolean := False);
   --  Deadline of the running entity: the tick budget left this round.
   function Deadline (State : Manager; Id : Entity_Id) return U64;
   function Lag (State : Manager; Id : Entity_Id) return I64;
   function Count (State : Manager) return Natural;
private
   function Resolve (State : Manager; Id : Entity_Id) return Natural;
end AxiomOS.Scheduler.EEVDF;
