with AxiomOS.HAL.Console;
with AxiomOS.HAL.Context;
with AxiomOS.HAL.CPU;
with AxiomOS.HAL.Clock;
with AxiomOS.HAL.Interrupts;
with AxiomOS.HAL.Timer;
with AxiomOS.Kernel.Locks;
with AxiomOS.Kernel.State;
with AxiomOS.Memory.Physical;
with AxiomOS.Raw;
with AxiomOS.SMP.Preemption;
with AxiomOS.SMP.Work;
package body AxiomOS.Kernel.Fibers is
   package Fair renames Scheduler.EEVDF;
   use type I64, U64, Fair.Entity_Id;
   subtype Slot is Id range 1 .. Id'Last;
   type Phase is (Unused, Ready, Running, Yielding, Parking, Notified, Blocked, Exited, Retiring);
   Stack_Pages : constant := 16;
   Migration_Interval : constant := 25_000;
   type Control is record
      State : Phase := Unused;
      Stack, Frame, Argument : U64;
      Action : Work;
      CPU : SMP.CPU_Index;
      Held : Natural := 0;
      Entity : Fair.Entity_Id := Fair.No_Entity;
      Migratable, At_Yield : Boolean := False;
      Credit, Migrated_At : U64 := 0;
      Extended : HAL.Context.Extended_Frame;
   end record;
   Fibers : array (Slot) of Control;
   type Local is record
      Current, Last : Id := No_Fiber;
      Frame : U64;
      Preemptible : Boolean := False with Volatile;
      Managed : Boolean := False with Volatile;
      Preemptions : U64 := 0 with Volatile;
      Extended : HAL.Context.Extended_Frame;
   end record;
   Locals : array (SMP.CPU_Index) of Local;
   Guard : Locks.Spinlock;
   Live : Natural := 0;
   type Launch_State is (Idle, Preparing, Running_Group, Cancelled);
   Launch : Launch_State := Idle with Atomic;
   Service_Count : Natural := 0;
   Enabled_CPUs : array (SMP.CPU_Index) of Boolean := (others => False) with Atomic_Components;
   function Serviced (CPU : SMP.CPU_Index) return Boolean is (CPU < Service_Count);
   function CPU_Index return SMP.CPU_Index is (SMP.CPU_Index (HAL.Context.CPU_Index));
   function Current return Id is (Locals (CPU_Index).Current);

   procedure Notify (CPU : SMP.CPU_Index) is
      Sent : Boolean;
      pragma Unreferenced (Sent);
   begin
      if CPU /= CPU_Index then
         HAL.CPU.Fence;
         Sent := HAL.Interrupts.Send_Reschedule (U64 (CPU), State.CPUs.CPUs (CPU).Hardware_Id);
      end if;
   end Notify;

   procedure Enable_CPU (CPU : SMP.CPU_Index) is
   begin
      Enabled_CPUs (CPU) := True;
   end Enable_CPU;

   procedure Start_Service (Participants : Positive; Result : out Status) is
      use type SMP.CPU_State;
   begin
      Result := Invalid_Argument;
      if CPU_Index /= State.CPUs.Bootstrap or else State.CPUs.Bootstrap /= 0 or else
        Participants > State.CPUs.Count then return; end if;
      Result := Busy;
      if Service_Count /= 0 then return; end if;
      Result := Invalid_Argument;
      for CPU in 0 .. Participants - 1 loop
         if State.CPUs.CPUs (CPU).State /= SMP.Online or else not Enabled_CPUs (CPU) then return; end if;
      end loop;
      Service_Count := Participants;
      Result := Success;
   end Start_Service;

   procedure Create (Action : not null Work; Argument : U64; CPU : SMP.CPU_Index; Result : out Status;
                     Migratable : Boolean := False) is
      Stack : U64;
   begin
      Result := Invalid_Argument;
      if not Serviced (CPU) then return; end if;
      Locks.Acquire (Guard);
      Result := No_Space;
      for Index in Slot loop
         if Fibers (Index).State = Unused then
            Locks.Acquire (State.Kernel_Page_Guard);
            Memory.Physical.Allocate (State.Pages, Stack_Pages, Page_Size, Memory.Physical.Kernel, Stack, Result);
            Locks.Release (State.Kernel_Page_Guard);
            if Result = Success then
               Fibers (Index) := (State => Ready, Stack => Stack, Frame => 0, Argument => Argument, Action => Action,
                                  CPU => CPU, Migratable => Migratable, Extended => (others => 0), others => <>);
               HAL.Context.Initialize_Extended (Raw.Number (Fibers (Index).Extended'Address));
               Live := Live + 1;
            end if;
            exit;
         end if;
      end loop;
      Locks.Release (Guard);
      if Result = Success then Notify (CPU); end if;
   end Create;

   procedure Submit (Action : not null Work; Argument : U64; CPU : SMP.CPU_Index; Result : out Status;
                     Migratable : Boolean := False)
     renames Create;

   function Drained return Boolean is
      Empty : Boolean;
   begin
      Locks.Acquire (Guard);
      Empty := Live = 0;
      Locks.Release (Guard);
      return Empty;
   end Drained;

   procedure Spawn (Action : not null Work; Argument : U64; CPU : SMP.CPU_Index; Result : out Status) is
   begin
      Result := Invalid_Argument;
      if Current = No_Fiber or else Locals (CPU_Index).Preemptible then return; end if;
      Create (Action, Argument, CPU, Result);
   end Spawn;

   procedure Switch_Back (Executing : Id) is
      Scheduler : Local renames Locals (CPU_Index);
   begin
      HAL.Context.Save_Extended (Raw.Number (Fibers (Executing).Extended'Address));
      HAL.Context.Restore_Extended (Raw.Number (Scheduler.Extended'Address));
      HAL.Context.Switch_Kernel (Raw.Number (Fibers (Executing).Frame'Address), Scheduler.Frame);
   end Switch_Back;

   procedure Preemptible_Work (Action : not null Work; Argument : U64) is
      Scheduler : Local renames Locals (CPU_Index);
   begin
      if Scheduler.Current = No_Fiber or else Scheduler.Preemptible or else Scheduler.Managed then
         HAL.Console.Panic ("invalid kernel preemptible scope");
      end if;
      Scheduler.Preemptible := True;
      HAL.Timer.Arm;
      HAL.Context.Enable_Kernel_IRQs;
      Action (Argument);
      HAL.CPU.Disable_Interrupts;
      HAL.Timer.Stop;
      Scheduler.Preemptible := False;
   end Preemptible_Work;

   procedure Tick with Export, Convention => C, External_Name => "axiom_kernel_tick";
   procedure Tick is
      Scheduler : Local renames Locals (CPU_Index);
      Executing : constant Id := Scheduler.Current;
      Scoped : constant Boolean := Scheduler.Preemptible;
   begin
      HAL.Timer.Acknowledge;
      if not (Scoped or else Scheduler.Managed) then return; end if;
      if SMP.Preemption.Spin_Protected then HAL.Timer.Arm; return; end if;
      Scheduler.Preemptible := False;
      Scheduler.Preemptions := Scheduler.Preemptions + 1;
      if Executing = No_Fiber then HAL.Console.Panic ("kernel tick outside fiber"); end if;
      Locks.Acquire (Guard);
      Fibers (Executing).State := Yielding;
      Locks.Release (Guard);
      Switch_Back (Executing);
      if Scoped then
         Scheduler.Preemptible := True;
         HAL.Timer.Arm;
      end if;
   end Tick;

   procedure Suspend (CPU : SMP.CPU_Index; Automatic : Boolean; Result : out Status) is
      Executing : constant Id := Current;
      Saved : U64 := 0;
   begin
      Result := Invalid_Argument;
      if Executing = No_Fiber or else not Serviced (CPU) then return; end if;
      if Locals (CPU_Index).Preemptible or else SMP.Preemption.Spin_Protected then return; end if;
      HAL.CPU.Mask_Interrupts (Saved);
      if Locals (CPU_Index).Managed and then Saved = 0 then return; end if;
      Locks.Acquire (Guard);
      Fibers (Executing).CPU := CPU;
      Fibers (Executing).State := Yielding;
      Fibers (Executing).At_Yield := Automatic and then Locals (CPU_Index).Managed and then
        Fibers (Executing).Migratable and then Fibers (Executing).Held = 0;
      Locks.Release (Guard);
      Switch_Back (Executing);
      HAL.CPU.Restore_Interrupts (Saved);
      Result := Success;
   end Suspend;

   procedure Migrate (CPU : SMP.CPU_Index; Result : out Status) is
   begin
      Suspend (CPU, False, Result);
   end Migrate;

   procedure Yield is
      Result : Status;
   begin
      Suspend (CPU_Index, True, Result);
      if Result /= Success then HAL.Console.Panic ("yield outside kernel fiber"); end if;
   end Yield;

   procedure Lock (Item : in out Mutex; Result : out Status) is
      Executing : constant Id := Current;
      Sleep : Boolean := False;
      Saved : U64 := 0;
   begin
      Result := Invalid_Argument;
      if Executing = No_Fiber or else Locals (CPU_Index).Preemptible then return; end if;
      HAL.CPU.Mask_Interrupts (Saved);
      if Locals (CPU_Index).Managed and then Saved = 0 then return; end if;
      Locks.Acquire (Guard);
      if Item.Owner = No_Fiber then
         Item.Owner := Executing;
         Fibers (Executing).Held := Fibers (Executing).Held + 1;
         Result := Success;
      elsif Item.Owner /= Executing then
         Item.Count := Item.Count + 1;
         Item.Queue (Item.Count) := Executing;
         Fibers (Executing).State := Parking;
         Sleep := True;
      end if;
      Locks.Release (Guard);
      if Sleep then
         Switch_Back (Executing);
         Result := Success;
      end if;
      HAL.CPU.Restore_Interrupts (Saved);
   end Lock;

   procedure Unlock (Item : in out Mutex; Result : out Status) is
      Executing : constant Id := Current;
      Remote_Waiter : SMP.CPU_Index := CPU_Index;
   begin
      Result := Permission_Denied;
      if Executing = No_Fiber or else Locals (CPU_Index).Preemptible then return; end if;
      Locks.Acquire (Guard);
      if Item.Owner = Executing then
         Fibers (Executing).Held := Fibers (Executing).Held - 1;
         if Item.Count = 0 then Item.Owner := No_Fiber;
         else
            Item.Owner := Item.Queue (1);
            Item.Count := Item.Count - 1;
            for Index in 1 .. Item.Count loop Item.Queue (Index) := Item.Queue (Index + 1); end loop;
            case Fibers (Item.Owner).State is
               when Parking => Fibers (Item.Owner).State := Notified;
               when Blocked =>
                  Fibers (Item.Owner).State := Ready;
                  Remote_Waiter := Fibers (Item.Owner).CPU;
               when others => HAL.Console.Panic ("kernel mutex waiter state");
            end case;
            Fibers (Item.Owner).Held := Fibers (Item.Owner).Held + 1;
         end if;
         Result := Success;
      end if;
      Locks.Release (Guard);
      Notify (Remote_Waiter);
   end Unlock;

   procedure Start with Convention => C, No_Return;
   procedure Start is
      Executing : constant Id := Current;
   begin
      if Locals (CPU_Index).Managed then HAL.Context.Enable_Kernel_IRQs; end if;
      Fibers (Executing).Action (Fibers (Executing).Argument);
      HAL.CPU.Disable_Interrupts;
      Locks.Acquire (Guard);
      if Fibers (Executing).Held /= 0 then HAL.Console.Panic ("kernel fiber exited with a mutex"); end if;
      Fibers (Executing).State := Exited;
      Locks.Release (Guard);
      Switch_Back (Executing);
      HAL.Console.Panic ("resumed dead kernel fiber");
   end Start;

   procedure Admit_Ready (CPU : SMP.CPU_Index; Queue : in out Fair.Manager; Result : out Status) is
   begin
      Result := Success;
      Locks.Acquire (Guard);
      for Item of Fibers loop
         if Item.State = Ready and then Item.CPU = CPU and then Item.Entity = Fair.No_Entity then
            Fair.Enqueue (Queue, Fair.Weight_Unit, 1, Item.Entity, Result, Credit => Item.Credit);
            exit when Result /= Success;
            Item.Credit := 0;
         end if;
      end loop;
      Locks.Release (Guard);
   end Admit_Ready;

   function Run_One (CPU : SMP.CPU_Index; Queue : access Fair.Manager := null;
                     Entity : Fair.Entity_Id := Fair.No_Entity;
                     Donation : SMP.CPU_Index := SMP.CPU_Index'Last) return Boolean is
      Scheduler : Local renames Locals (CPU);
      Selected : Id := No_Fiber;
      Destination : SMP.CPU_Index := CPU;
      Group_Finished, Retire : Boolean;
      Result : Status;
   begin
      if CPU /= CPU_Index or else not Serviced (CPU) or else Scheduler.Current /= No_Fiber then return False; end if;
      Locks.Acquire (Guard);
      for Offset in Slot loop
         declare
            Index : constant Slot := Id ((Natural (Scheduler.Last) + Natural (Offset) - 1) mod Natural (Id'Last) + 1);
         begin
            if Fibers (Index).State = Ready and then Fibers (Index).CPU = CPU and then
              Fibers (Index).Entity = Entity then
               Selected := Index;
               Fibers (Index).State := Running;
               Fibers (Index).At_Yield := False;
               exit;
            end if;
         end;
      end loop;
      Locks.Release (Guard);
      if Selected = No_Fiber then return False; end if;
      Scheduler.Current := Selected;
      Scheduler.Last := Selected;
      Scheduler.Managed := Queue /= null;
      HAL.Context.Save_Extended (Raw.Number (Scheduler.Extended'Address));
      HAL.Context.Restore_Extended (Raw.Number (Fibers (Selected).Extended'Address));
      if Scheduler.Managed then HAL.Timer.Arm; end if;
      if Fibers (Selected).Frame = 0 then
         HAL.Context.Start_Kernel (Raw.Number (Scheduler.Frame'Address),
           Fibers (Selected).Stack + Stack_Pages * Page_Size, Raw.Number (Start'Address));
      else
         HAL.Context.Switch_Kernel (Raw.Number (Scheduler.Frame'Address), Fibers (Selected).Frame);
      end if;
      if Scheduler.Managed then HAL.Timer.Stop; end if;
      Scheduler.Managed := False;
      Scheduler.Current := No_Fiber;
      Locks.Acquire (Guard);
      if Queue /= null then
         Fair.Tick (Queue.all);
         declare
            Item : Control renames Fibers (Selected);
            Now : constant U64 := HAL.Clock.Now;
         begin
            if Donation /= CPU and then Serviced (Donation) and then Item.State = Yielding and then Item.At_Yield and then
              (Item.Migrated_At = 0 or else Now - Item.Migrated_At >= Migration_Interval) then
               Item.Credit := U64 (I64'Max (0, Fair.Lag (Queue.all, Entity)));
               Item.CPU := Donation;
               Item.Migrated_At := Now;
            end if;
         end;
         if Fibers (Selected).State not in Yielding | Notified or else Fibers (Selected).CPU /= CPU then
            Fair.Remove (Queue.all, Entity, Result);
            if Result /= Success then HAL.Console.Panic ("kernel fiber run queue"); end if;
            Fibers (Selected).Entity := Fair.No_Entity;
         end if;
      end if;
      case Fibers (Selected).State is
         when Yielding | Notified =>
            Destination := Fibers (Selected).CPU;
            Fibers (Selected).State := Ready;
         when Parking => Fibers (Selected).State := Blocked;
         when Exited => Fibers (Selected).State := Retiring;
         when others => HAL.Console.Panic ("kernel fiber switch state");
      end case;
      Retire := Fibers (Selected).State = Retiring;
      Group_Finished := Live = 0;
      Locks.Release (Guard);
      if Retire then
         Locks.Acquire (State.Kernel_Page_Guard);
         Memory.Physical.Release (State.Pages, Fibers (Selected).Stack, Stack_Pages, Result);
         Locks.Release (State.Kernel_Page_Guard);
         if Result /= Success then HAL.Console.Panic ("kernel fiber stack reclamation"); end if;
         Locks.Acquire (Guard);
         Fibers (Selected).State := Unused;
         Live := Live - 1;
         Group_Finished := Live = 0;
         Locks.Release (Guard);
      end if;
      if Group_Finished and then Launch = Running_Group then
         for Peer in 0 .. Service_Count - 1 loop Notify (Peer); end loop;
      else
         Notify (Destination);
      end if;
      return True;
   end Run_One;

   function Dispatch (CPU : SMP.CPU_Index; Queue : not null access Fair.Manager;
                      Entity : Fair.Entity_Id; Donation : SMP.CPU_Index) return Boolean is
     (Run_One (CPU, Queue, Entity, Donation));

   procedure Run_On_CPU (CPU : SMP.CPU_Index; Result : out Status) is
      Last_Progress : U64 := HAL.Clock.Now;
      Done : Boolean;
   begin
      Result := Invalid_Argument;
      if CPU /= CPU_Index or else not Serviced (CPU) or else Current /= No_Fiber then return; end if;
      loop
         if Run_One (CPU) then
            Last_Progress := HAL.Clock.Now;
         else
            Locks.Acquire (Guard);
            Done := Live = 0;
            Locks.Release (Guard);
            exit when Done;
            if HAL.Clock.Now - Last_Progress >= 5_000_000 then Result := Timed_Out; return; end if;
            HAL.Timer.Arm;
            HAL.Interrupts.Wait_For_Interrupt;
            HAL.Timer.Stop;
         end if;
      end loop;
      Result := Success;
   end Run_On_CPU;

   procedure Run_Peer (CPU : SMP.CPU_Index; Argument : U64; Result : out Status) is
      pragma Unreferenced (Argument);
   begin
      while Launch = Preparing loop HAL.CPU.Pause; end loop;
      Result := Success;
      if Launch = Running_Group then Run_On_CPU (CPU, Result); end if;
   end Run_Peer;

   procedure Run (Action : not null Work; Argument : U64; Participants : Positive; Result : out Status) is
      use type SMP.Work.Ticket;
      Bootstrap : constant SMP.CPU_Index := State.CPUs.Bootstrap;
      Jobs : array (SMP.CPU_Index) of SMP.Work.Ticket := (others => SMP.Work.Invalid_Ticket);
      Peer_Result : Status;
   begin
      Result := Busy;
      if Launch /= Idle then return; end if;
      Start_Service (Participants, Result);
      if Result /= Success then return; end if;
      Launch := Preparing;
      Result := Success;
      for CPU in 1 .. Participants - 1 loop
         SMP.Work.Submit (CPU, Run_Peer'Access, 0, Jobs (CPU), Result);
         exit when Result /= Success;
      end loop;
      if Result = Success then Create (Action, Argument, Bootstrap, Result); end if;
      Launch := (if Result = Success then Running_Group else Cancelled);
      if Result = Success then
         Run_On_CPU (Bootstrap, Result);
         if Result /= Success then HAL.Console.Panic ("kernel fiber scheduler"); end if;
      end if;
      for CPU in 1 .. Participants - 1 loop
         if Jobs (CPU) /= SMP.Work.Invalid_Ticket then
            SMP.Work.Wait (Jobs (CPU), 5_000_000, Peer_Result);
            if Peer_Result /= Success then HAL.Console.Panic ("kernel fiber peer scheduler"); end if;
         end if;
      end loop;
      Service_Count := 0;
      Launch := Idle;
   end Run;

   Test_Lock : Mutex;
   Test_Phase : U64;
   Test_Peer_Ran : array (SMP.CPU_Index) of Boolean with Volatile_Components;
   procedure Seed_Extended (Tag : U64)
     with Import, Convention => C, External_Name => "axiom_probe_fp_seed";
   function Read_Extended return U64
     with Import, Convention => C, External_Name => "axiom_probe_fp_read";

   procedure Busy (Argument : U64) is
      CPU : constant SMP.CPU_Index := SMP.CPU_Index (Argument);
      Started : constant U64 := HAL.Clock.Now;
   begin
      while not Test_Peer_Ran (CPU) loop
         if HAL.Clock.Now - Started >= 5_000_000 then HAL.Console.Panic ("kernel timer did not preempt"); end if;
         HAL.CPU.Pause;
      end loop;
   end Busy;

   procedure Check_Preempt (Argument : U64) is
      CPU : constant SMP.CPU_Index := CPU_Index;
      Before : constant U64 := Locals (CPU).Preemptions;
      Result : Status;
   begin
      if Read_Extended /= 0 then HAL.Console.Panic ("uninitialized kernel FP context"); end if;
      Seed_Extended (Argument + 1);
      if Argument = 0 then
         Spawn (Check_Preempt'Access, 1, CPU, Result);
         if Result /= Success then HAL.Console.Panic ("kernel preemption witness creation"); end if;
         Preemptible_Work (Busy'Access, U64 (CPU));
         if Locals (CPU).Preemptions = Before then HAL.Console.Panic ("missing kernel preemption"); end if;
      else
         Test_Peer_Ran (CPU) := True;
      end if;
      if Read_Extended /= Argument + 1 then HAL.Console.Panic ("kernel FP state after preemption"); end if;
   end Check_Preempt;
   procedure Worker (Argument : U64) is
      Result : Status;
      Local_Value : U64 := Argument with Volatile;
      Started : U64;
      Waiting : Boolean;
   begin
      if Read_Extended /= 0 then HAL.Console.Panic ("uninitialized kernel FP context"); end if;
      Seed_Extended (Argument + 1);
      Lock (Test_Lock, Result);
      if Result /= Success or else Test_Phase /= Argument then HAL.Console.Panic ("kernel mutex owner"); end if;
      if Argument = 0 then
         Lock (Test_Lock, Result);
         if Result /= Invalid_Argument then HAL.Console.Panic ("kernel mutex recursion"); end if;
         Spawn (Worker'Access, 1, CPU_Index, Result);
         if Result /= Success then HAL.Console.Panic ("kernel mutex waiter creation"); end if;
         Started := HAL.Clock.Now;
         loop
            Yield;
            Locks.Acquire (Guard);
            Waiting := Test_Lock.Count = 1 and then Fibers (Test_Lock.Queue (1)).State = Blocked;
            Locks.Release (Guard);
            exit when Waiting;
            if HAL.Clock.Now - Started >= 5_000_000 then HAL.Console.Panic ("kernel mutex did not sleep"); end if;
         end loop;
         for Destination in 0 .. Service_Count - 1 loop
            Migrate (Destination, Result);
            if Result /= Success or else CPU_Index /= Destination or else Read_Extended /= Argument + 1 then
               HAL.Console.Panic ("kernel fiber migration");
            end if;
         end loop;
      end if;
      if Read_Extended /= Argument + 1 then HAL.Console.Panic ("kernel FP state after switch"); end if;
      if Local_Value /= Argument then HAL.Console.Panic ("kernel fiber stack state"); end if;
      Test_Phase := Argument + 1;
      Unlock (Test_Lock, Result);
      if Result /= Success then HAL.Console.Panic ("kernel mutex release"); end if;
   end Worker;

   procedure Start_Check (Argument : U64) is
      pragma Unreferenced (Argument);
      Result : Status;
   begin
      Test_Phase := 0;
      for CPU in 0 .. Service_Count - 1 loop
         Test_Peer_Ran (CPU) := False;
         Spawn (Check_Preempt'Access, 0, CPU, Result);
         if Result /= Success then HAL.Console.Panic ("kernel preemption probe creation"); end if;
      end loop;
      Spawn (Worker'Access, 0, State.CPUs.Bootstrap, Result);
      if Result /= Success then HAL.Console.Panic ("kernel fiber creation"); end if;
   end Start_Check;

   procedure Check (Participants : Positive; Result : out Status) is
      Available : constant Natural := State.Pages.Available;
   begin
      Run (Start_Check'Access, 0, Participants, Result);
      if Result /= Success then return; end if;
      if Participants > 1 then
         HAL.Console.Line ("AXIOM:KTHREAD:MIGRATE:PASS");
      end if;
      if Test_Phase /= 2 or else State.Pages.Available /= Available then Result := Corrupt; return; end if;
      HAL.Console.Line ("AXIOM:KTHREAD:PREEMPT:PASS");
      HAL.Console.Line ("AXIOM:KTHREAD:MUTEX:PASS");
   end Check;
end AxiomOS.Kernel.Fibers;
