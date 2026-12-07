with AxiomOS.SMP;
with AxiomOS.Scheduler.EEVDF;
with AxiomOS.Types; use AxiomOS.Types;
package AxiomOS.Kernel.Fibers is
   type Work is access procedure (Argument : U64);
   type Mutex is limited private;
   procedure Enable_CPU (CPU : SMP.CPU_Index);
   procedure Start_Service (Participants : Positive; Result : out Status);
   procedure Submit (Action : not null Work; Argument : U64; CPU : SMP.CPU_Index; Result : out Status;
                     Migratable : Boolean := False);
   function Drained return Boolean;
   Max_Fibers : constant := 16;
   procedure Admit_Ready (CPU : SMP.CPU_Index; Queue : in out Scheduler.EEVDF.Manager; Result : out Status);
   function Dispatch (CPU : SMP.CPU_Index; Queue : not null access Scheduler.EEVDF.Manager;
                      Entity : Scheduler.EEVDF.Entity_Id; Donation : SMP.CPU_Index) return Boolean;
   procedure Run (Action : not null Work; Argument : U64; Participants : Positive; Result : out Status);
   procedure Spawn (Action : not null Work; Argument : U64; CPU : SMP.CPU_Index; Result : out Status);
   procedure Yield;
   procedure Migrate (CPU : SMP.CPU_Index; Result : out Status);
   procedure Lock (Item : in out Mutex; Result : out Status);
   procedure Unlock (Item : in out Mutex; Result : out Status);
   procedure Preemptible_Work (Action : not null Work; Argument : U64);
   procedure Check (Participants : Positive; Result : out Status);
private
   type Id is range 0 .. Max_Fibers;
   No_Fiber : constant Id := 0;
   type Waiters is array (Positive range 1 .. Positive (Id'Last)) of Id;
   type Mutex is limited record
      Owner : Id := No_Fiber;
      Queue : Waiters := (others => No_Fiber);
      Count : Natural := 0;
   end record;
end AxiomOS.Kernel.Fibers;
