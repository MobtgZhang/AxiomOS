with AxiomOS.Kernel.State;
with AxiomOS.Types; use AxiomOS.Types;
with AxiomOS.Memory.Physical;
with AxiomOS.Memory.Heap;
with AxiomOS.Memory.Virtual;
with AxiomOS.SMP.Topology;
with AxiomOS.SMP.Startup;
with AxiomOS.Scheduler.Run_Queues;
with AxiomOS.IO.Handles;
with AxiomOS.IO.Streams;
with AxiomOS.VFS.Tmpfs;
with AxiomOS.Drivers.Registry;
with AxiomOS.Drivers.Lifecycle;
with AxiomOS.Raw;
with AxiomOS.HAL.Console;
with AxiomOS.HAL.CPU;
with AxiomOS.HAL.MMU;
with AxiomOS.Kernel.Locks;
with AxiomOS.Jobs;
with AxiomOS.Process.Domains;
with AxiomOS.Scheduler.Waits;
with AxiomOS.Scheduler.EEVDF;
with AxiomOS.Memory.Buddy;
with AxiomOS.Memory.VMA;
package body AxiomOS.Kernel.Selftest is
   use type U64, U32, U16, Memory.Physical.Owner;
   procedure Require (Condition : Boolean; Message : String) is
   begin if not Condition then HAL.Console.Panic (Message); end if; end Require;
   procedure Check_MMU_Rollback (Info : Boot.Protocol.Boot_Info) is
      Arena : Memory.Physical.Allocator;
      Backing, Root : U64;
      S : Status;
   begin
      Memory.Physical.Allocate (State.Pages, 4, Page_Size, Memory.Physical.Kernel, Backing, S);
      Require (S = Success, "MMU test backing");
      -- A real bounded arena forces failure at successive table allocations.
      -- No test changes the live allocator's free count or ownership metadata.
      for Budget in 0 .. 4 loop
         Memory.Physical.Reset (Arena);
         if Budget > 0 then
            Memory.Physical.Add_Region (Arena, Backing, U64 (Budget) * Page_Size, S);
            Require (S = Success, "MMU test arena");
         end if;
         HAL.MMU.Create (Arena, Info, Root, S);
         Require (S = Out_Of_Memory and Root = 0 and Arena.Available = Budget,
                  "MMU allocation rollback");
         if Budget > 0 then
            Memory.Physical.Allocate (Arena, Budget, Page_Size, Memory.Physical.Kernel, Root, S);
            Require (S = Success and Root = Backing, "MMU rollback ownership");
            Memory.Physical.Release (Arena, Root, Budget, S);
            Require (S = Success and Arena.Available = Budget, "MMU rollback release");
         end if;
      end loop;
      Memory.Physical.Release (State.Pages, Backing, 4, S);
      Require (S = Success, "MMU test release");
      HAL.Console.Line ("AXIOM:MMU:ROLLBACK:PASS");
   end Check_MMU_Rollback;
   --  Map through every level of the page table: scattered 4 KiB mappings
   --  that force new upper-level tables and 2 MiB splits on every backend.
   procedure Check_Four_Level_Walk (Info : Boot.Protocol.Boot_Info) is
      Arena : Memory.Physical.Allocator;
      Region, Backing, Root, PA : U64;
      Rights : Memory.Virtual.Permissions;
      S : Status;
      Available : constant Natural := State.Pages.Available;
      --  LoongArch's Create eagerly builds the whole 4 GiB / 4 KiB identity
      --  map (about 2053 table pages); size the arena for the most expensive
      --  backend. Every page is reclaimed by Destroy below.
      Walk_Pages : constant := 2100;
      VA : constant array (1 .. 4) of U64 :=
        (16#0000_0000_0000_1000#, 16#0000_0000_2040_1000#,
         16#0000_0000_4080_1000#, 16#0000_0081_00BF_F000#);
   begin
      Memory.Physical.Allocate (State.Pages, Walk_Pages, Page_Size,
                                Memory.Physical.Kernel, Region, S);
      Require (S = Success, "level test region");
      Memory.Physical.Allocate (State.Pages, 4, Page_Size, Memory.Physical.Kernel,
                                Backing, S);
      Require (S = Success, "level test backing");
      Memory.Physical.Reset (Arena);
      Memory.Physical.Add_Region (Arena, Region, U64 (Walk_Pages) * Page_Size, S);
      Require (S = Success, "level test arena");
      HAL.MMU.Create (Arena, Info, Root, S);
      Require (S = Success and Root /= 0, "level test root");
      for I in VA'Range loop
         HAL.MMU.Map_Page (Arena, Root, VA (I), Backing + U64 (I - 1) * Page_Size,
                           (True, True, False, False, False), S);
         Require (S = Success, "level test map");
      end loop;
      for I in VA'Range loop
         HAL.MMU.Query_Page (Root, VA (I), PA, Rights, S);
         Require (S = Success and then PA = Backing + U64 (I - 1) * Page_Size and then
                    not Rights.User and then Rights.Writable and then
                    not Rights.Executable,
                  "level test query");
      end loop;
      HAL.MMU.Destroy (Arena, Root);
      Require (Arena.Available = Walk_Pages, "four level reclaim");
      Memory.Physical.Release (State.Pages, Backing, 4, S);
      Require (S = Success, "level test backing release");
      Memory.Physical.Release (State.Pages, Region, Walk_Pages, S);
      Require (S = Success and State.Pages.Available = Available, "level test release");
      HAL.Console.Line ("AXIOM:MMU:LEVELS:PASS");
   end Check_Four_Level_Walk;

   --  Ticket spinlock, ownership-checked mutex and bounded semaphore over
   --  the real architecture atomics (single-core sequential semantics).
   procedure Check_Sync is
      use AxiomOS.Kernel.Locks;
      Lock : Spinlock;
      Guard : Mutex;
      Sema : Semaphore;
      S : Status;
   begin
      Initialize (Lock);
      for I in 1 .. 2 loop
         Acquire (Lock);
         Release (Lock);
      end loop;
      Acquire (Guard, 1, S);
      Require (S = Success, "sync mutex acquire");
      Require (Try_Acquire (Guard, 2) = Would_Block, "sync mutex conflict");
      Require (Try_Acquire (Guard, 1) = Invalid_Argument, "sync mutex recursion");
      Release (Guard, 2, S);
      Require (S = Permission_Denied, "sync mutex foreign release");
      Release (Guard, 1, S);
      Require (S = Success, "sync mutex release");
      Initialize (Sema, 1, 3);
      Up (Sema, S); Require (S = Success, "sync sema up");
      Up (Sema, S); Require (S = Success, "sync sema up 2");
      Up (Sema, S); Require (S = No_Space, "sync sema maximum");
      Require (Try_Down (Sema) = Success, "sync sema down");
      Require (Try_Down (Sema) = Success, "sync sema down 2");
      Require (Try_Down (Sema) = Success, "sync sema down 3");
      Require (Try_Down (Sema) = Would_Block, "sync sema empty");
      HAL.Console.Line ("AXIOM:SYNC:PASS");
   end Check_Sync;

   --  Full job lifecycle on the kernel job table: priority admission under
   --  a page budget, failure collection and cancellation.
   procedure Check_Jobs is
      use AxiomOS.Jobs;
      Program : String (1 .. Max_Program);
      Program_Length : Natural;
      Pages : U64;
      High, Low : Job_Id;
      Code : U32;
      S : Status;
   begin
      Initialize (State.Job_Table);
      Set_Page_Limit (State.Job_Table, 9);
      Submit (State.Job_Table, "/bin/init", 3, Jobs.System, 1000, 1, 0, Low, S);
      Require (S = Success, "job submit low");
      Submit (State.Job_Table, "/bin/other", 7, Jobs.Interactive, 1000, 9, 0, High, S);
      Require (S = Success and High /= Low, "job submit high");
      Admit (State.Job_Table, Program, Program_Length, Pages, High, S);
      Require (S = Success and then Program (1 .. Program_Length) = "/bin/other" and then
                 Pages = 9 and then Reserved_Pages (State.Job_Table) = 9,
               "job priority admission");
      Admit (State.Job_Table, Program, Program_Length, Pages, Low, S);
      Require (S = Out_Of_Memory, "job page budget");
      Fail (State.Job_Table, High, S);
      Require (S = Success and Reserved_Pages (State.Job_Table) = 0, "job fail releases pages");
      Wait (State.Job_Table, High, Code, S);
      Require (S = Success and Code = 127, "job failure exit code");
      Wait (State.Job_Table, High, Code, S);
      Require (S = Bad_Handle, "job collection frees the slot");
      Admit (State.Job_Table, Program, Program_Length, Pages, Low, S);
      Require (S = Success and then Program (1 .. Program_Length) = "/bin/init" and then
                 Pages = 1 and then Reserved_Pages (State.Job_Table) = 1,
               "job admission after collection");
      Cancel (State.Job_Table, Low, S);
      Require (S = Success and Reserved_Pages (State.Job_Table) = 0, "job cancel releases pages");
      Wait (State.Job_Table, Low, Code, S);
      Require (S = Bad_Handle, "cancelled job id invalid");
      Require (Count (State.Job_Table, Empty) = Max_Jobs, "job table drained");
      HAL.Console.Line ("AXIOM:JOBS:PASS");
   end Check_Jobs;

   --  ADR-0002 M1..M6 policy cores, on the real kernel image.
   procedure Check_Waits is
      use AxiomOS.Scheduler.Waits;
      Item : Wait_Channel;
      A, B : Token;
      Thread : U32;
      Count : Natural;
      S : Status;
   begin
      Initialize (Item);
      Sleep (Item, 11, A, S);
      Require (S = Success and A /= No_Token, "wait sleep");
      Sleep (Item, 22, B, S);
      Require (S = Success and B /= A, "wait second sleeper");
      Require (Waiters (Item) = 2, "wait count");
      Wake_One (Item, A, Thread, S);
      Require (S = Success and Thread = 11, "wait wake one");
      Wake_One (Item, A, Thread, S);
      Require (S = Bad_Handle, "wait stale token");
      Wake_All (Item, Count);
      Require (Count = 1, "wait wake all");
      Wake_All (Item, Count);
      Require (Count = 0 and Waiters (Item) = 0, "wait drained");
      HAL.Console.Line ("AXIOM:WAITS:PASS");
   end Check_Waits;

   procedure Check_VMA is
      use AxiomOS.Memory.VMA;
      Item : Table;
      S : Status;
   begin
      Initialize (Item);
      Map (Item, 16#1000#, 16#2000#,
           (Readable => True, Writable => True, others => False),
           Anonymous, 0, 0, S);
      Require (S = Success, "VMA map");
      Map (Item, 16#2000#, 16#1000#,
           (Readable => True, others => False), Anonymous, 0, 0, S);
      Require (S = Already_Exists, "VMA overlap");
      Require (Fault (Item, 16#1FFF#, True, False) = Success, "VMA write");
      Require (Fault (Item, 16#4000#, False, False) = Not_Found,
               "VMA unmapped");
      Protect (Item, 16#1000#, 16#1000#,
               (Readable => True, others => False), S);
      Require (S = Success and Areas (Item) = 2, "VMA split");
      Require (Fault (Item, 16#1000#, True, False) = Permission_Denied,
               "VMA protected");
      Unmap (Item, 16#1000#, 16#2000#, S);
      Require (S = Success and Areas (Item) = 0, "VMA unmap");
      HAL.Console.Line ("AXIOM:VMA:PASS");
   end Check_VMA;

   procedure Check_Buddy is
      use AxiomOS.Memory.Buddy;
      use type CPU_Index;
      Item : Allocator;
      Region : constant U64 := 16#2_0000_0000#;
      A, B : U64;
      S : Status;
      Cache : CPU_Index := 0;
   begin
      Initialize (Item, Region, Max_Pages, S);
      Require (S = Success and Free_Pages (Item) = Max_Pages,
               "buddy init");
      Allocate (Item, 8, Unmovable, A, S);
      Require (S = Success and A = Region, "buddy fallback alloc");
      Allocate (Item, 8, Movable, B, S);
      Require (S = Success and B = Region + 256 * Page_Size,
               "buddy split alloc");
      Release (Item, A, 8, S);
      Require (S = Success, "buddy release");
      Release (Item, B, 8, S);
      Require (S = Success and Free_Pages (Item) = Max_Pages,
               "buddy coalesce");
      Release (Item, B, 8, S);
      Require (S = Invalid_Argument, "buddy double free");
      Alloc_Page (Item, Cache, Movable, A, S);
      Require (S = Success and A = Region, "buddy cache page");
      Alloc_Page (Item, Cache, Movable, B, S);
      Require (S = Success and B = Region + Page_Size, "buddy cache next");
      Alloc_Page (Item, Cache, Movable, A, S);
      Require (S = Success, "buddy burst refill");
      Free_Page (Item, Cache, B, S);
      Require (S = Success, "buddy cache free");
      HAL.Console.Line ("AXIOM:BUDDY:PASS");
   end Check_Buddy;

   procedure Check_EEVDF is
      use AxiomOS.Scheduler.EEVDF;
      State : Manager;
      A, B : Entity_Id;
      S : Status;
   begin
      Initialize (State);
      Pick (State, A, S);
      Require (S = Not_Found, "eevdf empty pick");
      Enqueue (State, 1024, 3, A, S);
      Require (S = Success and A /= No_Entity, "eevdf enqueue");
      Enqueue (State, 512, 3, B, S);
      Require (S = Success, "eevdf second");
      Pick (State, A, S);
      Require (S = Success, "eevdf heavy first");
      Tick (State);
      Tick (State);
      Tick (State);
      Pick (State, B, S);
      Require (S = Success and B /= A, "eevdf yield to light");
      Tick (State);
      Tick (State);
      Tick (State);
      Pick (State, A, S);
      Require (S = Success and A /= B, "eevdf round robin");
      Remove (State, B, S);
      Require (S = Success, "eevdf remove");
      Remove (State, B, S);
      Require (S = Bad_Handle, "eevdf stale id");
      HAL.Console.Line ("AXIOM:EEVDF:PASS");
   end Check_EEVDF;

   procedure Check_Domains is
      use AxiomOS.Process.Domains;
      use type Domain_Id;
      Table : AxiomOS.Process.Domains.Table;
      First : Domain_Id;
      Bound : Limits;
      S : Status;
   begin
      Initialize (Table);
      Bound := (Pages => 10, Handles => 0, Threads => 0, Weight => 100);
      Create (Table, Bound, First, S);
      Require (S = Success and First /= No_Domain, "domain create");
      Charge (Table, First, Pages, 6, S);
      Require (S = Success and Holding (Table, First, Pages) = 6,
               "domain charge");
      Charge (Table, First, Pages, 5, S);
      Require (S = Out_Of_Memory, "domain bound");
      Charge (Table, First, Pages, 4, S);
      Require (S = Success, "domain fill");
      Refund (Table, First, Pages, 10, S);
      Require (S = Success, "domain refund");
      Destroy (Table, First, S);
      Require (S = Success and Count (Table) = 0, "domain destroy");
      HAL.Console.Line ("AXIOM:RSRC:PASS");
   end Check_Domains;

   procedure Run (Info : Boot.Protocol.Boot_Info) is
      S : Status;
      A, B : U64;
      Heap : Memory.Heap.Allocator;
      Available : constant Natural := State.Pages.Available;
      VM : Memory.Virtual.Address_Space;
      H : IO.Handle;
      N : VFS.Node_Id;
      Count, Device, Driver : Natural;
      Buffer : Bytes (0 .. 63);
      CPU : SMP.CPU_Index;
      Thread : U32;
   begin
      Memory.Physical.Allocate (State.Pages, 2, 8192, Memory.Physical.Kernel, A, S);
      Require (S = Success and then A mod 8192 = 0, "PMM allocation");
      Raw.Store64 (A, 16#0123456789ABCDEF#);
      Raw.Store64 (A + 4096, 16#FEDCBA9876543210#);
      Require (Raw.Load64 (A) = 16#0123456789ABCDEF# and then
               Raw.Load64 (A + 4096) = 16#FEDCBA9876543210#, "physical memory readback");
      Memory.Physical.Release (State.Pages, A, 2, S);
      Require (S = Success and State.Pages.Available = Available, "PMM release");
      HAL.Console.Line ("AXIOM:PMM:PASS");
      Check_MMU_Rollback (Info);
      Check_Four_Level_Walk (Info);
      Memory.Heap.Initialize (Heap);
      Memory.Heap.Allocate (Heap, State.Pages, 40, 16, A, S);
      Require (S = Success, "heap small allocation");
      Raw.Store64 (A, 123);
      Memory.Heap.Allocate (Heap, State.Pages, 6000, 4096, B, S);
      Require (S = Success, "heap large allocation");
      Raw.Store64 (B + 4096, 456);
      Require (Raw.Load64 (A) = 123 and Raw.Load64 (B + 4096) = 456, "heap memory");
      Memory.Heap.Free (Heap, State.Pages, A, S); Require (S = Success, "heap free");
      Memory.Heap.Free (Heap, State.Pages, B, S);
      Require (S = Success and State.Pages.Available = Available, "heap reclaim");
      HAL.Console.Line ("AXIOM:HEAP:PASS");
      Memory.Virtual.Map (VM, 4096, A, 4096, (True, False, True, True, False), S);
      Require (S = Success and then Memory.Virtual.Check_User (VM, 4096, 16), "VM policy");
      Require (not Memory.Virtual.Check_User (VM, 4096, 16, True), "VM permission");
      HAL.Console.Line ("AXIOM:VM:POLICY:PASS");
      IO.Handles.Open (State.Handles, State.Files, "/etc/motd", (True, False), H, S);
      Require (S = Success, "initramfs motd");
      IO.Streams.Read (State.Handles, State.Files, H, Buffer, Count, S);
      Require (S = Success and Count > 0, "initramfs read");
      IO.Handles.Close (State.Handles, State.Files, H, S);
      VFS.Tmpfs.Create (State.Files, "/tmp", VFS.Directory, N, S);
      Require (S = Success, "tmpfs mkdir");
      VFS.Tmpfs.Create (State.Files, "/tmp/check", VFS.Regular, N, S);
      Require (S = Success, "tmpfs create");
      IO.Handles.Open (State.Handles, State.Files, "/tmp/check", (True, True), H, S);
      Require (S = Success, "tmpfs open");
      IO.Streams.Write (State.Handles, State.Files, H, (65, 100, 97), Count, S);
      Require (S = Success and Count = 3, "tmpfs write");
      IO.Handles.Close (State.Handles, State.Files, H, S);
      HAL.Console.Line ("AXIOM:VFS:PASS");
      HAL.Console.Line ("AXIOM:IO:PASS");
      SMP.Topology.Register_CPU (State.CPUs, 0, True, CPU, S);
      Require (S = Success, "BSP registration");
      Scheduler.Run_Queues.Enqueue (State.CPUs, CPU, 1, S);
      Require (S = Success, "run queue enqueue");
      Scheduler.Run_Queues.Dequeue (State.CPUs, CPU, Thread, S);
      Require (S = Success and Thread = 1, "run queue dequeue");
      HAL.Console.Line ("AXIOM:SMP:POLICY:PASS");
      Drivers.Registry.Register_Driver (State.Devices, Drivers.Serial, 0, 0, Driver, S);
      Require (S = Success, "serial driver register");
      Drivers.Registry.Discover (State.Devices,
        (Class => Drivers.Serial, others => <>), Device, S);
      Require (S = Success, "serial discover");
      Drivers.Registry.Bind (State.Devices, Device, S);
      Require (S = Success, "serial driver bind");
      Drivers.Lifecycle.Set_Running (State.Devices, Device, S);
      Require (S = Success, "serial driver start");
      HAL.Console.Line ("AXIOM:DRIVERS:PASS");
      Check_Sync;
      Check_Jobs;
      Check_Waits;
      Check_VMA;
      Check_Buddy;
      Check_EEVDF;
      Check_Domains;
   end Run;
end AxiomOS.Kernel.Selftest;
