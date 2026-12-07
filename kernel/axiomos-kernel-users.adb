with AxiomOS.Architecture;
with Ada.Unchecked_Conversion;
with AxiomOS.Drivers.Virtio_Block;
with AxiomOS.Drivers.Virtio_Entropy;
with AxiomOS.Boot.ELF;
with AxiomOS.HAL.MMU;
with AxiomOS.HAL.Context;
with AxiomOS.HAL.Timer;
with AxiomOS.HAL.Interrupts;
with AxiomOS.HAL.CPU;
with AxiomOS.HAL.Console;
with AxiomOS.Kernel.State;
with AxiomOS.Kernel.Devices;
with AxiomOS.Kernel.Fibers;
with AxiomOS.Kernel.Locks;
with AxiomOS.Kernel.Storage_Console;
with AxiomOS.Kernel.Views;
with AxiomOS.Process.Table;
with AxiomOS.Security.Copies;
with AxiomOS.Memory.Spaces;
with AxiomOS.HAL.Clock;
with AxiomOS.Syscall.Dispatch;
with AxiomOS.Scheduler.EEVDF;
with AxiomOS.Jobs.Placement;
with AxiomOS.IO.Handles;
with AxiomOS.IO.Streams;
with AxiomOS.IO.Console;
with AxiomOS.Storage;
with AxiomOS.Storage.Ext;
with AxiomOS.Memory.Virtual;
with AxiomOS.Memory.Physical;
with AxiomOS.VFS.Tmpfs;
with AxiomOS.VFS.Mounts;
with AxiomOS.Raw;
with AxiomOS.SMP.Work;
with AxiomOS.SMP.Topology;
with AxiomOS.Thread_Probe;
package body AxiomOS.Kernel.Users is
   use type I64, U64, U32, U8, Process.PID, Process.Lifecycle, Scheduler.EEVDF.Entity_Id, VFS.Node_Kind;
   use type Jobs.Job_Id;
   type U64_Array is array (Natural range <>) of U64;
   Processes : Process.Manager;
   Reclaim_Cursor : Natural := 0;
   Kernel_Root : U64;
   Kernel_Root_Pages : Natural := 0;
   Guard : Locks.Spinlock renames State.Process_VM_Guard;
   package Block renames Drivers.Virtio_Block;
   use type Block.Request_Ticket;
   subtype Thread_Id is Natural range 0 .. Thread_Probe.Max_Threads;
   subtype Mutex_Id is Natural range 0 .. 4;
   type Wait_Queue is array (Positive range 1 .. Thread_Probe.Max_Threads) of Thread_Id;
   type User_Mutex is record
      Owner : Thread_Id := 0;
      Waiting : Wait_Queue := (others => 0);
      Count : Natural := 0;
   end record;
   type Thread_Lifecycle is (Unused, Pending, Runnable, Finished, Collected);
   subtype CPU_Request is Natural range 0 .. SMP.Max_CPUs;
   No_CPU : constant CPU_Request := CPU_Request'Last;
   type Request_Phase is (Vacant, Preparing, Queued, In_Flight, Ready);
   Max_IO_Length : constant := 4096;
   package Placement renames Jobs.Placement;
   Max_Runtime_CPUs : constant := 4;
   subtype Runtime_CPU is SMP.CPU_Index range 0 .. Max_Runtime_CPUs - 1;
   type Request_Operation is (Open_File, Read_Data, Write_Data, Edit_Metadata, Load_Process,
                              Reserve_Job, Install_Process, Install_Boot_Image, Resolve_Miss, User_Call, Copy_Read,
                              Commit_Read, Handle_Call, Retire_Stack, Retire_Process, Close_Process, Abort_Install,
                              Finalize_Process, Finalize_Abort, Wait_Exit, Deliver_Message,
                              Register_Child, Admit_Process, Forget_Child, Collect_Child, Open_Boot_Console);
   type Memory_Phase is (Resolve_Fault, Reclaim_Victim, Reclaim_Result);
   type Reclaim_Progress is record
      Phase : Memory_Phase := Resolve_Fault;
      Victim : Process.PID := Process.Kernel_PID;
      Attempts : Natural := 0;
      Budget : Natural := 128;
      Remaining : Natural := 16;
      Reclaimed : Natural := 0;
      Error : Status := Success;
   end record;
   type Owner_Call is record
      Phase : Request_Phase := Vacant;
      Caller : Process.PID := Process.Kernel_PID;
      Handle : IO.Handle := IO.Invalid_Handle;
      Address, Length : U64 := 0;
      Operation : Request_Operation := Read_Data;
      Number, Arg0, Arg1, Arg2 : U64 := 0;
      Owned, Shared : Boolean := False;
      Handle_Reserved : Boolean := False;
      Exit_Code : U32 := 0;
      Edit : VFS.Mounts.File_Edit := VFS.Mounts.Create;
      Path : String (1 .. VFS.Max_Path) := (others => ' ');
      Path_Length : Natural := 0;
      Permissions : IO.Rights := (False, False);
      IRQ_Completed : Boolean := False;
      Write_Miss : Boolean := False;
      Reclaim : Reclaim_Progress;
      Child : Process.PID := Process.Kernel_PID;
      Destination : CPU_Request := No_CPU;
      Tried : Placement.Attempts (Runtime_CPU) := (others => False);
      Retry_Job : Boolean := False;
      Mail : Process.Mailbox;
      Peer : Process.PID := Process.Kernel_PID;
      Sender_Parent : Process.PID := Process.Kernel_PID;
      Source : Bytes (0 .. Max_IO_Length - 1) := (others => 0);
      Reply : Syscall.Return_Value := (0, Success);
   end record;
   package Fair renames Scheduler.EEVDF;
   type Trap_Frame is new Bytes (1 .. HAL.Context.Max_User_Frame) with Alignment => 16;
   type Execution_Context is record
      Frame : aliased Trap_Frame := (others => 0);
      Extended : aliased HAL.Context.Extended_Frame := (others => 0);
   end record;
   type Execution_Access is access all Execution_Context;
   type Thread;
   type Thread_Access is access all Thread;
   type Thread is limited record
      Id : Process.PID := Process.Kernel_PID;
      Entity : Fair.Entity_Id := Fair.No_Entity;
      CPU : SMP.CPU_Index := 0;
      Generation : U32 := 0;
      Migrated_At : U64 := 0;
      Root : U64 := 0;
      Entry_Point, Argument : U64 := 0;
      Waiting_Child : Process.PID := Process.Kernel_PID;
      Stack : U64 := 0;
      Owner : Thread_Id := 0;
      Waiting_For : Mutex_Id := 0;
      Joining : Thread_Id := 0;
      Execution : aliased Execution_Context;
      Interrupted, Saved : Boolean := False;
      Retried_Fault_Page : U64 := U64'Last;
      Retried_Fault_Access : HAL.Context.Data_Fault := HAL.Context.Other_Fault;
      Failed_Miss_Page : U64 := U64'Last;
      Failed_Miss_Result : Status := Success;
      Request : Owner_Call;
   end record;
   Plan_Threads : constant := 2;
   type Thread_Array is array (Positive range <>) of aliased Thread;
   type Run_Plan is limited record
      Yield_Switched : Boolean := False;
      Child_Wait_Resumed : Boolean := False;
      Threads : Thread_Array (1 .. Plan_Threads);
      Queue : aliased Fair.Manager;
      Expect_Fault : Boolean := False;
      Expected_Address : U64 := 0;
      Copies : Natural := 0;
      Shared, Check_Read : Boolean := False;
      Probe_Group : Natural := 0;
   end record;
   type Plan_Access is access all Run_Plan;
   Plans : array (SMP.CPU_Index) of aliased Run_Plan;
   Requests_Per_CPU : constant := Process.Max_Processes * (Thread_Id'Last + 1) + Plan_Threads;
   subtype Request_Slot is Positive range 1 .. Requests_Per_CPU;
   type Request_Token is record
      Source : Runtime_CPU := 0;
      Slot : Request_Slot := Request_Slot'First;
      Generation : U64 := 0;
   end record;
   No_Request : constant Request_Token := (others => <>);
   type Owner_Message is record
      Token : Request_Token;
      Call : Owner_Call;
      Thread_Number : Thread_Id := 0;
      Thread_Generation : U32 := 0;
      Stack, Argument : U64 := 0;
   end record;
   type Handoff_State is (Free, Held, Posted);
   type Transfer_Cell is record
      Message : Owner_Message;
      Phase : Handoff_State := Free;
      Destination : Runtime_CPU := 0;
      Reply : Boolean := False;
   end record;
   type Transfer_Bank is array (Runtime_CPU, Request_Slot) of Transfer_Cell;
   type Continuation is record
      Generation : U64 := 0;
      Task_State : Thread_Access := null;
      Active : Boolean := False;
   end record;
   type Continuation_Table is array (Request_Slot) of Continuation;
   type Admission is record
      Id : Process.PID := Process.Kernel_PID;
      Number : Thread_Id := 0;
      Generation : U32 := 0;
      Root, Entry_Point, Stack, Argument, Credit, Migrated_At : U64 := 0;
      Migrating, Interrupted : Boolean := False;
      Retried_Fault_Page : U64 := U64'Last;
      Retried_Fault_Access : HAL.Context.Data_Fault := HAL.Context.Other_Fault;
      Failed_Miss_Page : U64 := U64'Last;
      Failed_Miss_Result : Status := Success;
      Registers : Execution_Context;
   end record;
   subtype PID_Slot is Positive range 1 .. Process.Max_Processes;
   type Child_Index is array (PID_Slot) of Process.PID;
   type Endpoint_Phase is (Inactive, Live, Draining, Exited, Collecting);
   type Group_Waiter is record
      Number : Thread_Id := 0;
      Token : Request_Token := No_Request;
   end record;
   type Group_Wait_Queue is array (Wait_Queue'Range) of Group_Waiter;
   type Owned_Mutex is record
      Holder : Thread_Id := 0;
      Waiting : Group_Wait_Queue;
      Count : Natural range 0 .. Group_Wait_Queue'Length := 0;
   end record;
   type Owned_Mutexes is array (Mutex_Id range 1 .. Mutex_Id'Last) of Owned_Mutex;
   type Member_Phase is (New_Member, Active_Member, Retired_Member, Reaped_Member);
   type Group_Member is record
      Phase : Member_Phase := New_Member;
      Generation, Code : U32 := 0;
      Joining : Thread_Id := 0;
      Waiter : Group_Waiter;
   end record;
   type Group_Members is array (Thread_Id range 1 .. Thread_Id'Last) of Group_Member;
   type Group_Owner is record
      Live : Natural range 0 .. Thread_Id'Last := 0;
      Members : Group_Members;
      Mutexes : Owned_Mutexes;
   end record;
   type Process_Endpoint is record
      Id, Parent : Process.PID := Process.Kernel_PID;
      Phase : Endpoint_Phase := Inactive;
      Children : Child_Index := (others => Process.Kernel_PID);
      Waiter : Request_Token := No_Request;
      Inbox : Process.Mailbox;
      Group : aliased Group_Owner;
   end record;
   type Process_Shard is array (PID_Slot) of aliased Process_Endpoint;
   type Endpoint_Access is access all Process_Endpoint;
   type Resident_Threads is array (PID_Slot, Positive range 1 .. Thread_Id'Last) of aliased Thread;
   type Continuation_Access is access all Continuation_Table;
   type CPU_Control is limited record
      Current : Process.PID := Process.Kernel_PID;
      Faulted : Boolean;
      Shared_Run, Thread_Exited : Boolean;
      Resident_Run : Boolean := False;
      Current_Thread : Thread_Id;
      Wait_Mutex : Mutex_Id;
      Wait_Thread : Thread_Id;
      Wait_Reply : Boolean;
      Wait_Child : Process.PID := Process.Kernel_PID;
      Yielding : Boolean := False;
      Current_Task : Thread_Access := null;
      Last_Balance : U64 := 0;
      Move_To : CPU_Request := No_CPU;
      Fault_Address, Active_Frame : U64;
      Dispatch_View_Checked : Boolean := False;
   end record;
   type Control_Access is access all CPU_Control;
   type Private_State is limited record
      Cookie : U64 with Volatile;
      Context : aliased HAL.Context.Local_State;
      Control : aliased CPU_Control;
      Pending : aliased Continuation_Table;
      Family : Process_Shard;
      Threads : Resident_Threads;
      Plan : aliased Run_Plan;
   end record;
   type Private_State_Access is access all Private_State;
   function To_Private_State is new Ada.Unchecked_Conversion (U64, Private_State_Access);
   Private_Stride : constant U64 := HAL.MMU.Identity_Block;
   Private_Area : constant U64 := Max_Runtime_CPUs * Private_Stride;
   Trap_Stack_Pages : constant := 64;
   Trap_Stack_Bytes : constant U64 := Trap_Stack_Pages * Page_Size;
   Scheduler_Stack_Bytes : constant U64 := 64 * Page_Size;
   Trap_Stack_Offset : constant U64 := Page_Size;
   Scheduler_Stack_Offset : constant U64 := Trap_Stack_Offset + Trap_Stack_Bytes + Page_Size;
   Private_State_Offset : constant U64 := Scheduler_Stack_Offset + Scheduler_Stack_Bytes;
   Private_State_Bytes : constant U64 := ((Private_State'Object_Size / 8 + Page_Size - 1) / Page_Size) * Page_Size;
   Owner_Backing : U64 := 0;
   Owner_Views : array (Runtime_CPU) of Views.CPU_View;
   Private_Online : Boolean := False;
   Audit_Private : Boolean := False with Atomic;
   type Orphan_Notice is record
      Parent, Child : Process.PID := Process.Kernel_PID;
   end record;

   procedure Clear_Admission (Item : out Admission) is
   begin
      Item := (others => <>);
   end Clear_Admission;

   generic
      type Item_Type is private;
      Capacity : Positive;
      with procedure Clear (Item : out Item_Type) is null;
   package Queues is
      type Inbox_Index is mod Max_Runtime_CPUs * Requests_Per_CPU;
      type Inbox_Entries is array (Inbox_Index range <>) of Item_Type;
      type Inbox is limited record
         Lock : Locks.Spinlock;
         Items : Inbox_Entries (0 .. Inbox_Index (Capacity - 1));
         Head, Tail : Inbox_Index := 0;
         Count : Natural := 0 with Atomic;
      end record;
      procedure Post (Box : in out Inbox; Item : Item_Type);
      procedure Take (Box : in out Inbox; Item : out Item_Type; Found : out Boolean);
   end Queues;

   package body Queues is
      procedure Post (Box : in out Inbox; Item : Item_Type) is
      begin
         Locks.Acquire (Box.Lock);
         if Box.Count = Capacity then HAL.Console.Panic ("owner inbox overflow"); end if;
         Box.Items (Box.Tail) := Item;
         Box.Tail := (if Box.Tail = Box.Items'Last then 0 else Box.Tail + 1);
         Box.Count := Box.Count + 1;
         Locks.Release (Box.Lock);
      end Post;

      procedure Take (Box : in out Inbox; Item : out Item_Type; Found : out Boolean) is
      begin
         Locks.Acquire (Box.Lock);
         Found := Box.Count /= 0;
         if Found then
            Item := Box.Items (Box.Head);
            Clear (Box.Items (Box.Head));
            Box.Head := (if Box.Head = Box.Items'Last then 0 else Box.Head + 1);
            Box.Count := Box.Count - 1;
         end if;
         Locks.Release (Box.Lock);
      end Take;
   end Queues;

   package Requests is new Queues (Request_Token, Max_Runtime_CPUs * Requests_Per_CPU);
   package Admission_Queues is new Queues (Admission, Process.Max_Processes * Thread_Id'Last, Clear_Admission);
   package Orphan_Queues is new Queues (Orphan_Notice, Process.Max_Processes);
   type CPU_Inboxes is limited record
      Admissions : Admission_Queues.Inbox;
      Replies, Memory_Requests : Requests.Inbox;
      Orphans : Orphan_Queues.Inbox;
   end record;
   type Inbox_Bank is array (Runtime_CPU) of CPU_Inboxes;
   type CPU_Summary is limited record
      Assigned, Free_Page_Summary, Runnable_Count, Outstanding : Natural := 0 with Atomic;
      Orphan_Active, Private_Audited : Boolean := False with Atomic;
      Active_Root, Shootdown_Count : U64 := 0 with Atomic;
   end record;
   type CPU_Summaries is array (SMP.CPU_Index) of CPU_Summary;
   type Root_Gate is limited record
      Lock : Locks.Spinlock;
      Revoking : Boolean := False with Atomic;
   end record;
   type Root_Gate_Bank is array (PID_Slot) of Root_Gate;
   type Owner_Transport is limited record
      Transfers : Transfer_Bank;
      Inboxes : Inbox_Bank;
      IO_Inbox : Requests.Inbox;
      CPUs : CPU_Summaries;
      Roots : Root_Gate_Bank;
   end record;
   type Transport_Access is access all Owner_Transport;
   function To_Transport is new Ada.Unchecked_Conversion (U64, Transport_Access);
   Boot_Transport : aliased Owner_Transport;
   Transport_Base : constant U64 := Memory.Virtual.Owner_Window + Private_Area;
   Transport_Bytes : constant U64 := ((Owner_Transport'Object_Size / 8 + Page_Size - 1) / Page_Size) * Page_Size;
   function Wire return not null Transport_Access is
     (if Private_Online then To_Transport (Transport_Base) else Boot_Transport'Access);

   type Boot_CPU_State is limited record
      Local : aliased HAL.Context.Local_State;
      Trap_Stack : U64;
      Pending : aliased Continuation_Table;
      Control : aliased CPU_Control;
   end record;
   Boot_CPUs : array (SMP.CPU_Index) of Boot_CPU_State;
   Children : Thread_Array (1 .. Process.Max_Processes);
   type Thread_Control is record
      State : Thread_Lifecycle := Unused;
      Context : Thread_Access := null;
      Entry_Point : U64 := 0;
      Code, Generation : U32 := 0;
      Joiner, Join_Target : Thread_Id := 0;
   end record;
   type Thread_Controls is array (Thread_Id range 1 .. Thread_Id'Last) of Thread_Control;
   type User_Mutexes is array (Mutex_Id range 1 .. Mutex_Id'Last) of User_Mutex;
   type Thread_Group is limited record
      Threads : Thread_Controls;
      Workers : Thread_Array (1 .. Thread_Id'Last - 1);
      Mutexes : User_Mutexes;
      Limit, Live, CPU_Count : Natural := 0;
      Parks, Joins, Migrations : Natural := 0;
   end record;
   Groups : array (Positive range 1 .. Process.Max_Processes) of Thread_Group;
   pragma Compile_Time_Error (Fair.Max_Entities < Process.Max_Processes * Thread_Id'Last + Fibers.Max_Fibers,
                             "run queue cannot hold all runtime entities");
   Stack_Size : constant U64 := Thread_Probe.Stack_Pages * Page_Size;
   function Stack_Top (Index : Natural) return U64 is
     (Thread_Probe.Stack_Region + U64 (Index + 1) * Thread_Probe.Stack_Stride);
   type Transfer_Phase is (Fetching, Storing, Flushing);
   IO_Stack_Pages : constant := 64;
   IO_Stack : U64 := 0;
   Scheduler_Frame, Worker_Frame : aliased U64;
   subtype Ticket_Slot is Positive range 1 .. Block.Async_Depth;
   type Worker_Tickets is array (Ticket_Slot) of Block.Request_Ticket;
   type IO_Continuation is record
      Tickets : Worker_Tickets := (others => Block.Invalid_Ticket);
      Waiting : Ticket_Slot := Ticket_Slot'First;
      Active, Abort_Requested : Boolean := False;
      Read_Wakes, Read_Batches, Flush_Wakes : Natural := 0;
      Write_Failed_On_IRQ : Boolean := False;
   end record;
   Worker : IO_Continuation;
   Console_IO : Owner_Call;
   IO_Owner : Runtime_CPU := 0;
   IO_Busy : Boolean := False with Atomic;
   Console_Enabled : Boolean := False with Atomic;
   Job_Owners : array (Runtime_CPU) of Jobs.Manager;
   Process_Jobs : array (Children'Range) of Jobs.Job_Id := (others => Jobs.No_Job);
   Job_Completed : Boolean := False;
   Job_Rejected : Boolean := False with Atomic;
   Memory_Domains : Positive := 1;
   type Page_Pool_Access is access all Memory.Physical.Allocator;
   Page_Pools : array (SMP.CPU_Index range 0 .. Max_Runtime_CPUs - 1) of aliased Memory.Physical.Allocator;
   Partitioned : Boolean := False;
   IO_Message : Owner_Message;
   IO_Progress : U64 := 0 with Atomic;
   Open_Wakes, Read_Wakes, Read_Batches : Natural := 0;
   Remote_Read_Resumes : Natural := 0;
   Remote_Map, Remote_Unmap, Remote_Protect, Remote_Copy_Out, Remote_Thread_Stack : Boolean := False;
   Remote_Stack_Reclaimed, Remote_Process_Reclaimed : Boolean := False;
   Remote_Image_Installed : Boolean := False;
   Remote_Edit_Resumes : Natural := 0;
   Remote_Edit_Unsupported : Boolean := False;
   Local_Read_Resumes : Natural := 0;
   Read_Peer_Ran, IO_Overlap : Boolean := False;
   Saved_Info : Boot.Protocol.Boot_Info;
   Serving_CPUs : Natural := 0;
   Residents : Natural := 0;
   Resident_Entry : Process.PID := Process.Kernel_PID;
   Resident_Entry_CPU : CPU_Request := No_CPU with Atomic;
   Resident_Exit : U32 := U32'Last;
   Resident_Remote_Completed : Boolean := False;
   Owner_Wait_Parked, Owner_Wait_Ready, Owner_IPC, Owner_Orphan : Boolean := False with Atomic;
   Owner_Mutex_Parked, Owner_Join_Parked : Boolean := False with Atomic;
   Remote_Owner_Wait, Remote_Owner_IPC : Boolean := False with Atomic;
   Remote_IO_IRQ : Boolean := False with Atomic;
   Resident_Free_Pages : array (SMP.CPU_Index range 0 .. Max_Runtime_CPUs - 1) of Natural;
   Resident_Free_Kernel : Natural;
   Resident_Open_References : Natural;
   Resident_User_Dispatches : U64 := 0 with Atomic;
   Resident_Fiber_Interleaved : Boolean := False;
   Fiber_Probe_Started : Boolean := False;
   Fiber_Probe_Moved : Boolean := False with Atomic;
   Resident_Miss_Local, Resident_Miss_Remote : Boolean := False;
   Extended_Mode : U64 := 0;
   type Balance_Phase is (Not_Started, Idle_Target, Busy_Target);
   Balance_Probe : Balance_Phase := Not_Started;
   Balance_Probe_Moved, Busy_Donation : Boolean := False;
   Balance_Probe_Exits : Natural := 0;
   Boot_Loads : Natural := 0;
   Boot_Count : Natural := 0;
   type Boot_Admission is record
      Id : Process.PID;
      Argument : U64;
      Destination : CPU_Request;
   end record;
   Boot_Batch : array (Positive range 1 .. Process.Max_Processes) of Boot_Admission;
   Boot_Image : Bytes (0 .. VFS.Max_File_Size - 1);
   Boot_Image_Length : Natural;
   type Staged_Image is record
      Data : Bytes (0 .. VFS.Max_File_Size - 1);
      Length : Natural;
   end record;
   Images : array (Positive range 1 .. Process.Max_Processes) of Staged_Image;
   Balance_Interval : constant U64 := 20_000;
   function This_CPU return SMP.CPU_Index is (SMP.CPU_Index (HAL.Context.CPU_Index));
   procedure Kick (CPU : SMP.CPU_Index);
   function Private_Base (CPU : Runtime_CPU) return U64 is
     (Memory.Virtual.Owner_Window + U64 (CPU) * Private_Stride);

   function Local_Private return not null Private_State_Access is
     (To_Private_State (Private_Base (This_CPU) + Private_State_Offset));

   function Local_Control return not null Control_Access is
     (if Private_Online then Local_Private.Control'Access else Boot_CPUs (This_CPU).Control'Access);

   function Local_Pending return not null Continuation_Access is
     (if Private_Online then Local_Private.Pending'Access else Boot_CPUs (This_CPU).Pending'Access);

   function Local_Plan return not null Plan_Access is
     (if Private_Online then Local_Private.Plan'Access else Plans (This_CPU)'Access);

   function Execution_For (Task_State : in out Thread) return not null Execution_Access is
   begin
      if Task_State.CPU /= This_CPU then HAL.Console.Panic ("execution state outside owner"); end if;
      return Task_State.Execution'Unchecked_Access;
   end Execution_For;

   procedure Initialize_Extended (Registers : in out Execution_Context) is
   begin
      Raw.Zero (Raw.Number (Registers.Extended'Address), U64 (HAL.Context.Extended_Frame'Length));
      HAL.Context.Initialize_Extended (Raw.Number (Registers.Extended'Address));
   end Initialize_Extended;

   function Cookie_For (CPU : Runtime_CPU) return U64 is (16#A710_0000_0000_0000# + U64 (CPU));

   procedure Verify_View (Root : U64; CPU : Runtime_CPU) is
      Physical : U64;
      Rights : Memory.Virtual.Permissions;
      Result : Status;
      procedure Verify_Page (VA, PA : U64; Present : Boolean) is
      begin
         HAL.MMU.Query_Page (Root, VA, Physical, Rights, Result);
         if Present then
            if Result /= Success or else Physical /= PA or else not Rights.Readable or else
              not Rights.Writable or else Rights.User or else Rights.Executable then
               HAL.Console.Panic ("invalid owner window mapping");
            end if;
         elsif Result /= Not_Found then
            HAL.Console.Put ("owner window alias VA="); HAL.Console.Hex (VA);
            HAL.Console.Put (" PA="); HAL.Console.Hex (Physical);
            HAL.Console.Line (" " & Status'Image (Result));
            HAL.Console.Panic ("unexpected owner window alias");
         end if;
      end Verify_Page;
   begin
      for Peer in Runtime_CPU loop
         for Page in 0 .. Private_Stride / Page_Size - 1 loop
            declare Offset : constant U64 := Page * Page_Size;
            begin
               Verify_Page (Private_Base (Peer) + Offset, Owner_Backing + U64 (Peer) * Private_Stride + Offset,
                            Peer = CPU and then
                            (Offset in Trap_Stack_Offset .. Trap_Stack_Offset + Trap_Stack_Bytes - 1 or else
                             Offset in Scheduler_Stack_Offset .. Private_State_Offset + Private_State_Bytes - 1));
            end;
         end loop;
      end loop;
      for Page in 0 .. HAL.MMU.Owner_Identity_Hole / Page_Size - 1 loop
         Verify_Page (Owner_Backing + Page * Page_Size, 0, False);
      end loop;
      for Page in 0 .. Transport_Bytes / Page_Size - 1 loop
         Verify_Page (Transport_Base + Page * Page_Size,
                      Owner_Backing + Private_Area + Page * Page_Size, True);
      end loop;
   end Verify_View;

   procedure Prepare_Owner_Views is
      Result : Status;
   begin
      if Private_State_Offset + Private_State_Bytes > Private_Stride or else
        Transport_Bytes > HAL.MMU.Owner_Identity_Hole - Private_Area then
         HAL.Console.Panic ("owner mapping exceeds its aperture");
      end if;
      if Boot_Transport.IO_Inbox.Count /= 0 or else
        (for some Link of Boot_Transport.Inboxes => Link.Admissions.Count /= 0 or else Link.Replies.Count /= 0 or else
           Link.Memory_Requests.Count /= 0 or else Link.Orphans.Count /= 0) or else
        (for some Cell of Boot_Transport.Transfers => Cell.Phase /= Free) then
         HAL.Console.Panic ("boot transport still in use");
      end if;
      for CPU in 0 .. Serving_CPUs - 1 loop
         Views.Create (Owner_Views (CPU), State.Pages, Kernel_Root, Private_Base (CPU) + Trap_Stack_Offset,
                       Owner_Backing + U64 (CPU) * Private_Stride + Trap_Stack_Offset, Trap_Stack_Bytes,
                       Scheduler_Stack_Offset - Trap_Stack_Offset, Scheduler_Stack_Bytes + Private_State_Bytes,
                       Transport_Base, Owner_Backing + Private_Area, Transport_Bytes, Result);
         if Result /= Success then HAL.Console.Panic ("owner page tables: " & Status'Image (Result)); end if;
         Verify_View (Views.Idle_Root (Owner_Views (CPU)), CPU);
      end loop;
      Private_Online := True;
   end Prepare_Owner_Views;

   procedure Enter_Owner_View (CPU : Runtime_CPU) is
      Dispatch_Root : constant U64 := Views.Bind (Owner_Views (CPU), Kernel_Root);
      Saved_IRQs : U64 := 0;
   begin
      if CPU /= This_CPU then HAL.Console.Panic ("invalid owner view entry"); end if;
      HAL.CPU.Mask_Interrupts (Saved_IRQs);
      HAL.MMU.Activate (Views.Idle_Root (Owner_Views (CPU)));
      declare
         Stack_Top : constant U64 := Private_Base (CPU) + Trap_Stack_Offset + Trap_Stack_Bytes;
         Shard : Private_State renames Local_Private.all;
      begin
         HAL.Context.Rebind (Stack_Top, U64 (CPU), Shard.Context);
         Shard.Cookie := Cookie_For (CPU);
         Shard.Pending := (others => (others => <>));
         Shard.Family := (others => (others => <>));
         Shard.Plan.Shared := False;
         Shard.Plan.Check_Read := False;
         Shard.Plan.Copies := 0;
         Shard.Plan.Yield_Switched := False;
         Shard.Plan.Child_Wait_Resumed := False;
         Fair.Initialize (Shard.Plan.Queue);
         Verify_View (Dispatch_Root, CPU);
         HAL.MMU.Activate (Dispatch_Root);
         if This_CPU /= CPU or else Shard.Cookie /= Cookie_For (CPU) then
            HAL.Console.Panic ("owner view switch lost private state");
         end if;
         HAL.MMU.Activate (Views.Idle_Root (Owner_Views (CPU)));
      end;
      HAL.CPU.Restore_Interrupts (Saved_IRQs);
   end Enter_Owner_View;

   procedure Audit_Local_Shard (CPU : Runtime_CPU) is
      Shard : Private_State renames Local_Private.all;
      Stack_Probe : aliased U64 := 0;
      Stack_Address : constant U64 := Raw.Number (Stack_Probe'Address);
   begin
      if Shard.Cookie /= Cookie_For (CPU) or else
        Stack_Address not in Private_Base (CPU) + Scheduler_Stack_Offset .. Private_Base (CPU) + Private_State_Offset - 1 or else
        Shard.Control.Current_Task /= null or else Shard.Control.Active_Frame /= 0 or else
        (for some Slot in Request_Slot => Shard.Pending (Slot).Active or else
           Shard.Pending (Slot).Task_State /= null or else Wire.Transfers (CPU, Slot).Phase /= Free) or else
        (for some Task_State of Shard.Threads => Task_State.Id /= Process.Kernel_PID) or else
        (for some Family of Shard.Family => Family.Phase /= Inactive or else Family.Waiter /= No_Request or else
           Family.Inbox.Length /= 0 or else (for some Child of Family.Children => Child /= Process.Kernel_PID)) then
         HAL.Console.Panic ("resident private shard did not drain");
      end if;
      Wire.CPUs (CPU).Private_Audited := True;
      Kick (State.CPUs.Bootstrap);
   end Audit_Local_Shard;

   function Memory_Owner (Id : Process.PID) return SMP.CPU_Index is
      Slot : constant Natural := Process.Table.Slot_Of (Id);
   begin
      if Slot = 0 or else Slot > Process.Max_Processes then HAL.Console.Panic ("invalid memory owner PID"); end if;
      return (Slot - 1) mod Memory_Domains;
   end Memory_Owner;

   function Local_Endpoint (Id : Process.PID) return not null Endpoint_Access is
      Slot : constant Natural := Process.Table.Slot_Of (Id);
      CPU : constant SMP.CPU_Index := This_CPU;
   begin
      if not Private_Online or else Memory_Owner (Id) /= CPU then
         HAL.Console.Panic ("process endpoint outside owner");
      end if;
      return Local_Private.Family ((Slot - 1) / Memory_Domains + 1)'Access;
   end Local_Endpoint;

   function Pages_For (Root : U64) return not null Page_Pool_Access is
   begin
      if Partitioned then
         for CPU in 0 .. Memory_Domains - 1 loop
            if Memory.Physical.Contains (Page_Pools (CPU), Root) then return Page_Pools (CPU)'Access; end if;
         end loop;
         HAL.Console.Panic ("user root outside physical allocation domains");
      end if;
      return State.Pages'Access;
   end Pages_For;

   procedure Partition_Pages (Result : out Status) is
      Budget : constant Natural := State.Pages.Available;
      Target : constant Natural := (Budget - Natural'Min (Budget, State.Pages.Emergency_Reserve)) / (Memory_Domains + 1);
      Minimum : constant Natural := Kernel_Root_Pages + 2 * Thread_Probe.Stack_Pages;
      Min_Run : constant := 64;
      Backing : U64;
      Remaining : Natural;
      Run : Natural;
      Release_Result : Status;
      procedure Rollback is
      begin
         for CPU in 0 .. Memory_Domains - 1 loop
            for Index in reverse 1 .. Page_Pools (CPU).Region_Count loop
               declare
                  Region : Memory.Physical.Region renames Page_Pools (CPU).Regions (Index);
               begin
                  Memory.Physical.Release (State.Pages, Region.Base,
                    Positive ((Region.End_Address - Region.Base) / Page_Size), Release_Result);
                  if Release_Result /= Success then HAL.Console.Panic ("physical domain rollback"); end if;
               end;
            end loop;
            Memory.Physical.Reset (Page_Pools (CPU));
         end loop;
         if State.Pages.Available /= Budget then HAL.Console.Panic ("physical domain rollback count"); end if;
      end Rollback;
   begin
      if Target <= Minimum then
         Result := Out_Of_Memory;
         return;
      end if;
      for CPU in 0 .. Memory_Domains - 1 loop
         Remaining := Target;
         while Remaining >= Min_Run and then Page_Pools (CPU).Region_Count < Memory.Physical.Max_Regions loop
            Run := Remaining;
            loop
               Memory.Physical.Allocate (State.Pages, Run, Page_Size, Memory.Physical.Kernel, Backing, Result);
               exit when Result /= Out_Of_Memory or else Run / 2 < Min_Run;
               Run := Run / 2;
            end loop;
            exit when Result = Out_Of_Memory;
            if Result /= Success then Rollback; return; end if;
            Memory.Physical.Add_Region (Page_Pools (CPU), Backing, U64 (Run) * Page_Size, Result, In_Place => True);
            if Result /= Success then
               Memory.Physical.Release (State.Pages, Backing, Run, Release_Result);
               if Release_Result /= Success then HAL.Console.Panic ("physical domain rollback"); end if;
               Rollback;
               return;
            end if;
            Remaining := Remaining - Run;
         end loop;
         if Page_Pools (CPU).Available < Minimum then
            Rollback;
            Result := Out_Of_Memory;
            return;
         end if;
      end loop;
      Partitioned := True;
      Result := Success;
   end Partition_Pages;

   function Available_Kernel_Pages return Natural is
      Total : Natural;
   begin
      Locks.Acquire (State.Kernel_Page_Guard);
      Total := State.Pages.Available;
      Locks.Release (State.Kernel_Page_Guard);
      return Total;
   end Available_Kernel_Pages;
   procedure Kick (CPU : SMP.CPU_Index) is
      Sent : Boolean;
      pragma Unreferenced (Sent);
   begin
      if CPU /= This_CPU then
         HAL.CPU.Fence;
         Sent := HAL.Interrupts.Send_Reschedule (U64 (CPU), State.CPUs.CPUs (CPU).Hardware_Id);
      end if;
   end Kick;

   function New_Request (Task_State : Thread_Access := null) return Request_Token is
      CPU : constant Runtime_CPU := This_CPU;
      Local : CPU_Summary renames Wire.CPUs (CPU);
   begin
      for Slot in Request_Slot loop
         declare
            Pending : Continuation renames Local_Pending.all (Slot);
         begin
            if not Pending.Active and then Pending.Generation /= U64'Last then
               Pending := (Pending.Generation + 1, Task_State, True);
               Local.Outstanding := Local.Outstanding + 1;
               Wire.Transfers (CPU, Slot).Message.Token := (CPU, Slot, Pending.Generation);
               Wire.Transfers (CPU, Slot).Phase := Held;
               Wire.Transfers (CPU, Slot).Destination := CPU;
               return (CPU, Slot, Pending.Generation);
            end if;
         end;
      end loop;
      HAL.Console.Panic ("source request table exhausted");
   end New_Request;

   procedure Send (Box : in out Requests.Inbox; Destination : Runtime_CPU;
                   Message : Owner_Message; Reply : Boolean := False) is
      Cell : Transfer_Cell renames Wire.Transfers (Message.Token.Source, Message.Token.Slot);
   begin
      if Cell.Phase /= Held or else Cell.Destination /= This_CPU or else
        Cell.Message.Token /= Message.Token or else Message.Token.Generation = 0 then
         HAL.Console.Panic ("invalid request handoff");
      end if;
      Cell.Message := Message;
      Cell.Phase := Posted;
      Cell.Destination := Destination;
      Cell.Reply := Reply;
      Requests.Post (Box, Message.Token);
      Kick (Destination);
   end Send;

   procedure Receive (Box : in out Requests.Inbox; Message : in out Owner_Message;
                      Found : out Boolean; Reply : Boolean := False) is
      Token : Request_Token;
   begin
      Requests.Take (Box, Token, Found);
      if not Found then return; end if;
      declare Cell : Transfer_Cell renames Wire.Transfers (Token.Source, Token.Slot);
      begin
         if Cell.Phase /= Posted or else Cell.Destination /= This_CPU or else Cell.Reply /= Reply or else
           Cell.Message.Token /= Token or else (Reply and then Token.Source /= This_CPU) then
            HAL.Console.Panic ("stale or misrouted request token");
         end if;
         Message := Cell.Message;
         Cell.Phase := Held;
      end;
   end Receive;

   function Take_Reply (CPU : Runtime_CPU) return Thread_Access is
      Message : Owner_Message;
      Found : Boolean;
   begin
      Receive (Wire.Inboxes (CPU).Replies, Message, Found, Reply => True);
      if not Found then return null; end if;
      declare
         Pending : Continuation renames Local_Pending.all (Message.Token.Slot);
         Task_State : constant Thread_Access := Pending.Task_State;
      begin
         if not Pending.Active or else Pending.Generation /= Message.Token.Generation or else
           Message.Call.Phase /= Ready then HAL.Console.Panic ("invalid source reply"); end if;
         if Task_State /= null then
            if Task_State.Request.Phase /= Queued or else Task_State.CPU /= CPU or else
              Task_State.Id /= Message.Call.Caller or else Task_State.Owner /= Message.Thread_Number or else
              Task_State.Generation /= Message.Thread_Generation then HAL.Console.Panic ("invalid parked thread"); end if;
            Task_State.Request := Message.Call;
         end if;
         Pending.Active := False;
         Pending.Task_State := null;
         Wire.Transfers (CPU, Message.Token.Slot) := (others => <>);
         Wire.CPUs (CPU).Outstanding := Wire.CPUs (CPU).Outstanding - 1;
         return Task_State;
      end;
   end Take_Reply;

   procedure Post_IO (Message : Owner_Message) is
   begin
      Send (Wire.IO_Inbox, IO_Owner, Message);
   end Post_IO;

   procedure Post_Admission (Destination : Runtime_CPU; Item : Admission) is
   begin
      Admission_Queues.Post (Wire.Inboxes (Destination).Admissions, Item);
      Kick (Destination);
   end Post_Admission;

   procedure Drop_Execution (Task_State : in out Thread) is
   begin
      if Task_State.CPU /= This_CPU or else Task_State.Entity /= Fair.No_Entity or else Task_State.Request.Phase /= Vacant then
         HAL.Console.Panic ("execution still owned by scheduler or request");
      end if;
      Task_State.Execution := (others => <>);
      Task_State.Request := (others => <>);
      Task_State.Root := 0;
      Task_State.Id := Process.Kernel_PID;
   end Drop_Execution;

   procedure Move_Execution (Task_State : in out Thread; Destination : Runtime_CPU; Credit : U64 := 0) is
      Item : constant Admission := (Id => Task_State.Id, Number => Task_State.Owner,
         Generation => Task_State.Generation, Root => Task_State.Root,
         Entry_Point => Task_State.Entry_Point, Stack => Task_State.Stack,
         Argument => Task_State.Argument, Credit => Credit, Migrated_At => HAL.Clock.Now, Migrating => True,
         Interrupted => Task_State.Interrupted, Retried_Fault_Page => Task_State.Retried_Fault_Page,
         Retried_Fault_Access => Task_State.Retried_Fault_Access, Failed_Miss_Page => Task_State.Failed_Miss_Page,
         Failed_Miss_Result => Task_State.Failed_Miss_Result, Registers => Task_State.Execution);
   begin
      if Destination = This_CPU or else not Task_State.Saved then HAL.Console.Panic ("invalid execution handoff"); end if;
      Drop_Execution (Task_State);
      Post_Admission (Destination, Item);
   end Move_Execution;

   procedure Idle_Until_Interrupt is
   begin
      HAL.Timer.Arm;
      HAL.Interrupts.Wait_For_Interrupt;
      HAL.Timer.Stop;
   end Idle_Until_Interrupt;
   Text_Start : aliased U8 with Import, External_Name => "__text_start";
   Text_End : aliased U8 with Import, External_Name => "__text_end";
   RO_Start : aliased U8 with Import, External_Name => "__ro_start";
   RO_End : aliased U8 with Import, External_Name => "__ro_end";
   Data_Start : aliased U8 with Import, External_Name => "__data_start";
   Data_End : aliased U8 with Import, External_Name => "__data_end";

   package User_Copy is new Security.Copies (Raw.Copy, Raw.Number);
   function Quiesce (Slot : Positive; Root : U64) return Boolean;
   procedure Resume_Root (Slot : Positive);
   procedure Load (Info : Boot.Protocol.Boot_Info; Path : String;
                   Id : out Process.PID; Result : out Status; Shared_Threads : Natural := 0;
                   May_Edit_Files : Boolean := False; Parent : Process.PID := Process.Kernel_PID;
                   Transport : Storage.Device := (others => <>));
   procedure Read_Image (Path : String; Image : out Bytes; Length : out Natural;
                         Result : out Status; Transport : Storage.Device);
   procedure Reserve_Process (Parent : Process.PID; Id : out Process.PID; Result : out Status;
                              Home : CPU_Request := No_CPU);
   procedure Close_Handles (Slot : Positive);
   procedure Populate_Under_Pressure (Pages : in out Memory.Physical.Allocator;
                                      Caller : Process.Process_Record; Address, Length : U64;
                                      Write : Boolean; Result : out Status) is
      Budget : Natural := 128;
      Remaining : Natural := 16;
      Reclaimed : Natural;
      Victim_Result : Status;
   begin
      Memory.Spaces.Populate_With_Reclaim (Pages, Caller.Space, Caller.Hardware_Root,
                                           Address, Length, Write, Result);
      if Result /= Out_Of_Memory then return; end if;
      for Attempt in Processes.Entries'Range loop
         exit when Budget = 0 or else Remaining = 0;
         Reclaim_Cursor := Reclaim_Cursor mod Process.Max_Processes + 1;
         declare
            Victim : Process.Process_Record renames Processes.Entries (Reclaim_Cursor);
         begin
            if Victim.State in Process.Ready | Process.Running | Process.Blocked and then
              Victim.Hardware_Root /= 0 and then Victim.Hardware_Root /= Caller.Hardware_Root and then
              (for some Index in 1 .. Victim.Space.Count => Victim.Space.Entries (Index).Deferred)
            then
               if not Quiesce (Reclaim_Cursor, Victim.Hardware_Root) then Result := Timed_Out; return; end if;
               Memory.Spaces.Reclaim_Zero_Pages (Pages, Victim.Space, Victim.Hardware_Root,
                                                Budget, Remaining, Reclaimed, Victim_Result);
               Resume_Root (Reclaim_Cursor);
               if Victim_Result /= Success then Result := Victim_Result; return; end if;
               if Reclaimed /= 0 then
                  Remaining := Remaining - Reclaimed;
                  Memory.Spaces.Populate (Pages, Caller.Space, Caller.Hardware_Root, Address, Length, Write, Result);
                  exit when Result /= Out_Of_Memory;
               end if;
            end if;
         end;
      end loop;
   end Populate_Under_Pressure;

   procedure Populate_Buffer (Pages : in out Memory.Physical.Allocator;
                              Caller : Process.Process_Record; Address, Length : U64;
                              Write : Boolean; Result : out Status; Reclaim_Peers : Boolean := True;
                              Known_Slot : Natural := 0) is
      Slot : Natural := Known_Slot;
   begin
      if Length = 0 or else Memory.Virtual.Check_User (Caller.Space, Address, Length, Write, Resident => True) then
         Result := Success;
      elsif not Memory.Virtual.Check_User (Caller.Space, Address, Length, Write) then
         Result := Permission_Denied;
      else
         if Slot = 0 then
            for Candidate in Processes.Entries'Range loop
               if Processes.Entries (Candidate).State in Process.Ready | Process.Running | Process.Blocked and then
                 Processes.Entries (Candidate).Hardware_Root = Caller.Hardware_Root then
                  Slot := Candidate;
                  exit;
               end if;
            end loop;
         end if;
         if Slot = 0 or else Caller.Hardware_Root = 0 then HAL.Console.Panic ("unregistered user root"); end if;
         if not Quiesce (Slot, Caller.Hardware_Root) then
            Result := Timed_Out;
         elsif Reclaim_Peers then
            Populate_Under_Pressure (Pages, Caller, Address, Length, Write, Result);
            Resume_Root (Slot);
         else
            Memory.Spaces.Populate_With_Reclaim (Pages, Caller.Space, Caller.Hardware_Root,
                                                 Address, Length, Write, Result);
            Resume_Root (Slot);
         end if;
      end if;
   end Populate_Buffer;

   procedure Prepare_Buffer (Caller : Process.Process_Record; Address, Length : U64;
                             Write : Boolean; Result : out Status) is
   begin
      Populate_Buffer (Pages_For (Caller.Hardware_Root).all, Caller, Address, Length, Write, Result,
                       Reclaim_Peers => not Partitioned);
   end Prepare_Buffer;
   procedure Prepare_Owned_Buffer (Caller : Process.Process_Record; Slot : Positive;
                                   Address, Length : U64; Write : Boolean; Result : out Status) is
   begin
      Populate_Buffer (Page_Pools (This_CPU), Caller, Address, Length, Write, Result,
                       Reclaim_Peers => False, Known_Slot => Slot);
   end Prepare_Owned_Buffer;
   procedure Copy_In (Caller : Process.Process_Record; Address : U64;
                       Buffer : out Bytes; Result : out Status) is
   begin
      Prepare_Buffer (Caller, Address, U64 (Buffer'Length), False, Result);
      if Result = Success then User_Copy.Read (Caller.Space, Address, Buffer, Result); end if;
   end Copy_In;
   procedure Copy_Out (Caller : Process.Process_Record; Address : U64;
                        Buffer : Bytes; Result : out Status) is
   begin
      Prepare_Buffer (Caller, Address, U64 (Buffer'Length), True, Result);
      if Result = Success then User_Copy.Write (Caller.Space, Address, Buffer, Result); end if;
   end Copy_Out;
   package Dispatcher is new Syscall.Dispatch (Copy_In, Copy_Out, Prepare_Buffer);

   function Encode (Reply : Syscall.Return_Value) return U64 is
     (if Reply.Error = Success then Reply.Value else 0 - U64 (Status'Pos (Reply.Error) + 1));

   procedure Await_Chunk (Slot : Ticket_Slot; Operation : Transfer_Phase; LBA : U64;
                          Buffer : in out Bytes; Result : out Status) is
      Empty : Bytes (1 .. 0);
      Signalled : Boolean;
      Legacy : constant Boolean := IO_Message.Token /= No_Request and then not IO_Message.Call.Owned;
   begin
      Worker.Waiting := Slot;
      loop
         if Legacy then Locks.Release (Guard); end if;
         HAL.Context.Switch_Kernel (Raw.Number (Worker_Frame'Address), Scheduler_Frame);
         if Legacy then Locks.Acquire (Guard); end if;
         if Worker.Abort_Requested then Result := IO_Error; return; end if;
         Signalled := Block.Request_Signalled (Worker.Tickets (Slot));
         if Operation = Fetching then Block.Collect (Worker.Tickets (Slot), Buffer, Result);
         else Block.Collect (Worker.Tickets (Slot), Empty, Result); end if;
         exit when Result /= Would_Block;
      end loop;
      if Signalled then
         if Result = Success then IO_Progress := IO_Progress + 1; end if;
         if Result = Success and then This_CPU /= State.CPUs.Bootstrap then Remote_IO_IRQ := True; end if;
         if Operation = Fetching and then Result = Success then Worker.Read_Wakes := Worker.Read_Wakes + 1;
         elsif Operation = Flushing and then Result = Success then Worker.Flush_Wakes := Worker.Flush_Wakes + 1;
         elsif Operation = Storing and then Result = IO_Error then Worker.Write_Failed_On_IRQ := True;
         end if;
      end if;
      if Result = Timed_Out then
         HAL.Console.Put ("VFS block request timed out: operation=");
         HAL.Console.Hex (U64 (Transfer_Phase'Pos (Operation)));
         HAL.Console.Put (" sector="); HAL.Console.Hex (LBA); HAL.Console.Line ("");
      end if;
      Worker.Tickets (Slot) := Block.Invalid_Ticket;
   end Await_Chunk;

   procedure Transfer_Chunk (Operation : Transfer_Phase; LBA : U64;
                             Buffer : in out Bytes; Result : out Status) is
      Slot : constant Ticket_Slot := Ticket_Slot'First;
      Ticket : Block.Request_Ticket renames Worker.Tickets (Slot);
   begin
      if Worker.Abort_Requested then Result := IO_Error; return; end if;
      case Operation is
         when Fetching => Block.Start_Read (LBA, Ticket, Result, Wake_Scheduler => True, Length => Buffer'Length);
         when Storing => Block.Start_Write (LBA, Buffer, Ticket, Result, Wake_Scheduler => True);
         when Flushing => Block.Start_Flush (Ticket, Result, Wake_Scheduler => True);
      end case;
      if Result = Success then Await_Chunk (Slot, Operation, LBA, Buffer, Result); end if;
   end Transfer_Chunk;

   procedure Read_Blocked (Offset : U64; Buffer : out Bytes; Result : out Status) is
      Cursor : U64 := Offset;
      Chunk : Bytes (0 .. Block.Max_Request_Bytes - 1);
      Done, First, Count, Payload : Natural := 0;
   begin
      Buffer := (others => 0);
      Result := Invalid_Argument;
      if Offset > Block.Capacity or else U64 (Buffer'Length) > Block.Capacity - Offset then return; end if;
      while Done < Buffer'Length loop
         First := Natural (Cursor mod Block.Sector_Size);
         Count := Natural'Min (Chunk'Length - First, Buffer'Length - Done);
         Payload := (First + Count + Block.Sector_Size - 1) / Block.Sector_Size * Block.Sector_Size;
         Transfer_Chunk (Fetching, Cursor / Block.Sector_Size, Chunk (0 .. Payload - 1), Result);
         if Result /= Success then return; end if;
         Buffer (Buffer'First + Done .. Buffer'First + Done + Count - 1) := Chunk (First .. First + Count - 1);
         Done := Done + Count;
         Cursor := Cursor + U64 (Count);
      end loop;
      Result := Success;
   end Read_Blocked;

   procedure Write_Blocked (Offset : U64; Buffer : Bytes; Result : out Status) is
      Cursor : U64 := Offset;
      Chunk : Bytes (0 .. Block.Max_Request_Bytes - 1);
      Done, First, Count, Payload : Natural := 0;
   begin
      Result := Invalid_Argument;
      if Offset > Block.Capacity or else U64 (Buffer'Length) > Block.Capacity - Offset then return; end if;
      while Done < Buffer'Length loop
         First := Natural (Cursor mod Block.Sector_Size);
         if First = 0 and then Buffer'Length - Done >= Block.Sector_Size then
            Count := Natural'Min (Chunk'Length, Buffer'Length - Done) / Block.Sector_Size * Block.Sector_Size;
            Payload := Count;
         else
            Count := Natural'Min (Block.Sector_Size - First, Buffer'Length - Done);
            Payload := Block.Sector_Size;
            Transfer_Chunk (Fetching, Cursor / Block.Sector_Size, Chunk (0 .. Payload - 1), Result);
            if Result /= Success then return; end if;
         end if;
         Chunk (First .. First + Count - 1) := Buffer (Buffer'First + Done .. Buffer'First + Done + Count - 1);
         Transfer_Chunk (Storing, Cursor / Block.Sector_Size, Chunk (0 .. Payload - 1), Result);
         if Result /= Success then return; end if;
         Done := Done + Count;
         Cursor := Cursor + U64 (Count);
      end loop;
      Result := Success;
   end Write_Blocked;

   procedure Flush_Blocked (Result : out Status) is
      Empty : Bytes (1 .. 0);
   begin
      Transfer_Chunk (Flushing, 0, Empty, Result);
   end Flush_Blocked;

   function Backend return Storage.Device is
     ((Read => Block.Read'Access, Write => Block.Write'Access, Flush => Block.Flush'Access, others => <>));
   function Transport return Storage.Device is
     ((Read => Read_Blocked'Access, Write => Write_Blocked'Access, Flush => Flush_Blocked'Access, others => <>));

   procedure Read_Regular (Node : VFS.Node_Id; Offset : U64; Buffer : out Bytes;
                           Count : out Natural; Result : out Status) is
      Plan : Storage.Ext.Transfer_Plan;
      type Read_Piece is record
         LBA : U64;
         First, Payload, Destination, Length : Natural;
      end record;
      Batch : array (Ticket_Slot) of Read_Piece;
      Chunk : Bytes (0 .. Block.Max_Request_Bytes - 1);
      Pending, Planned : Natural := 0;

      procedure Finish_Batch is
         Before : constant Natural := Worker.Read_Wakes;
         Status_Of_Read : Status;
      begin
         for Slot in Ticket_Slot'First .. Pending loop
            declare Piece : Read_Piece renames Batch (Slot);
            begin
               Await_Chunk (Slot, Fetching, Piece.LBA, Chunk (0 .. Piece.Payload - 1), Status_Of_Read);
               if Worker.Abort_Requested then Result := IO_Error; return; end if;
               if Result = Success then Result := Status_Of_Read; end if;
               if Result = Success then
                  Buffer (Piece.Destination .. Piece.Destination + Piece.Length - 1) :=
                    Chunk (Piece.First .. Piece.First + Piece.Length - 1);
               end if;
            end;
         end loop;
         if Result = Success and then Pending = Batch'Length and then Worker.Read_Wakes - Before = Pending then
            Worker.Read_Batches := Worker.Read_Batches + 1;
         end if;
         Pending := 0;
      end Finish_Batch;
   begin
      Buffer := (others => 0);
      Count := 0;
      VFS.Mounts.Plan_EXT_Read (State.Files, Node, Offset, Buffer'Length, Block.Read'Access,
                              Read_Blocked'Access, Plan, Result);
      if Result = Unsupported and then not Worker.Abort_Requested then
         VFS.Mounts.Read (State.Files, Node, Offset, Buffer, Count, Result, Transport);
         return;
      end if;
      if Result /= Success then return; end if;
      for Index in 1 .. Plan.Count loop
         declare Span : Storage.Ext.Transfer_Span renames Plan.Spans (Index);
         begin
            if not Span.Hole then
               declare
                  Slot : constant Ticket_Slot := Pending + 1;
                  First : constant Natural := Natural (Span.Disk_Offset mod Block.Sector_Size);
                  Payload : constant Natural := (First + Span.Length + Block.Sector_Size - 1) /
                    Block.Sector_Size * Block.Sector_Size;
                  LBA : constant U64 := Span.Disk_Offset / Block.Sector_Size;
               begin
                  Block.Start_Read (LBA, Worker.Tickets (Slot), Result, Wake_Scheduler => True, Length => Payload);
                  if Result /= Success then exit; end if;
                  Batch (Slot) := (LBA, First, Payload, Buffer'First + Planned, Span.Length);
                  Pending := Pending + 1;
               end;
            end if;
            Planned := Planned + Span.Length;
            if Pending = Batch'Length then Finish_Batch; end if;
            if Result /= Success then exit; end if;
         end;
      end loop;
      if Pending /= 0 and then not Worker.Abort_Requested then Finish_Batch; end if;
      if Result = Success then Count := Planned; end if;
   end Read_Regular;

   procedure Copy_Read_Result (Request : in out Owner_Call; Caller : Process.Process_Record) is
   begin
      if Request.Reply.Error /= Success then return; end if;
      if Request.Reply.Value > Request.Length or else Request.Reply.Value > Max_IO_Length then
         Request.Reply.Error := Corrupt;
      elsif not Memory.Virtual.Check_User (Caller.Space, Request.Address, Request.Length, True) then
         Request.Reply.Error := Permission_Denied;
      elsif Request.Reply.Value > 0 then
         Copy_Out (Caller, Request.Address, Request.Source (0 .. Natural (Request.Reply.Value) - 1), Request.Reply.Error);
      end if;
   end Copy_Read_Result;

   procedure Finish_Read (Request : in out Owner_Call; Caller : in out Process.Process_Record) is
      Index : constant Natural := IO.Handles.Resolve (Caller.Handles, Request.Handle);
   begin
      if not Request.Handle_Reserved then return; end if;
      if Index = 0 or else not Caller.Handles.Entries (Index).IO_Pending then
         HAL.Console.Panic ("lost read handle reservation");
      end if;
      declare
         Entry_State : IO.Handle_Entry renames Caller.Handles.Entries (Index);
      begin
         if Request.Reply.Error = Success then Entry_State.Offset := Entry_State.Offset + Request.Reply.Value; end if;
         Entry_State.IO_Pending := False;
         Request.Handle_Reserved := False;
         if Request.Reply.Error /= Success then Request.Reply.Value := 0; end if;
      end;
   end Finish_Read;

   procedure Run_Call (Request : in out Owner_Call) is
      Slot, Index, Count : Natural;
      Handle : IO.Handle;
      Async : constant Boolean := IO_Stack /= 0;
      function Signed is new Ada.Unchecked_Conversion (U64, I64);
   begin
      Request.Reply := (0, Corrupt);
      if Request.Operation = Edit_Metadata then
         VFS.Mounts.Edit_File (State.Files, Request.Path (1 .. Request.Path_Length), Request.Edit,
           Request.Length, Request.Reply.Error, Backend, (if Async then Transport else (others => <>)));
         return;
      end if;
      if Request.Owned then Locks.Acquire (Guard); end if;
      Slot := Process.Table.Resolve (Processes, Request.Caller);
      if Request.Owned then Locks.Release (Guard); end if;
      if Slot = 0 then return; end if;
      declare
         Caller : Process.Process_Record renames Processes.Entries (Slot);
      begin
         if Request.Operation = Load_Process then
            if Request.Owned then
               if Request.Child = Process.Kernel_PID then HAL.Console.Panic ("job without reservation"); end if;
               declare Image : Staged_Image renames Images (Process.Table.Slot_Of (Request.Child));
               begin
                  Read_Image (Request.Path (1 .. Request.Path_Length), Image.Data, Image.Length,
                              Request.Reply.Error, (if Async then Transport else (others => <>)));
               end;
            else
               declare
                  Child : Process.PID;
               begin
                  Load (Saved_Info, Request.Path (1 .. Request.Path_Length), Child, Request.Reply.Error,
                        Parent => Request.Caller, Transport => Transport);
                  Request.Reply.Value := U64 (Child);
               end;
            end if;
            return;
         end if;
         if Request.Operation = Open_File then
            IO.Handles.Open (Caller.Handles, State.Files, Request.Path (1 .. Request.Path_Length), Request.Permissions,
              Handle, Request.Reply.Error, Block.Read'Access, (if Async then Read_Blocked'Access else null));
            if Request.Reply.Error = Success then Request.Reply.Value := U64 (Handle); end if;
            return;
         end if;
         if Request.Operation = Handle_Call then
            Handle := IO.Handle (Request.Arg0);
            case Request.Number is
               when 4 => IO.Handles.Close (Caller.Handles, State.Files, Handle, Request.Reply.Error);
               when 14 =>
                  Request.Reply.Error := Invalid_Argument;
                  if Request.Arg2 <= 2 then
                     IO.Streams.Seek (Caller.Handles, State.Files, Handle, Signed (Request.Arg1),
                       IO.Streams.Seek_Origin'Val (Request.Arg2), Request.Reply.Value, Request.Reply.Error);
                  end if;
               when 15 =>
                  declare Kind : VFS.Node_Kind;
                  begin
                     IO.Streams.Stat (Caller.Handles, State.Files, Handle, Request.Reply.Value, Kind, Request.Reply.Error);
                  end;
               when 16 =>
                  Request.Reply.Error := Invalid_Argument;
                  if Request.Arg1 <= 3 then
                     IO.Handles.Duplicate (Caller.Handles, State.Files, IO.Handle (Request.Arg0),
                       ((Request.Arg1 and 1) /= 0, (Request.Arg1 and 2) /= 0), Handle, Request.Reply.Error);
                     if Request.Reply.Error = Success then Request.Reply.Value := U64 (Handle); end if;
                  end if;
               when others => HAL.Console.Panic ("invalid VFS handle call");
            end case;
            return;
         end if;
         Index := IO.Handles.Resolve (Caller.Handles, Request.Handle);
         if Index = 0 then Request.Reply.Error := Bad_Handle; return; end if;
         declare
            Entry_State : IO.Handle_Entry renames Caller.Handles.Entries (Index);
         begin
            if Request.Owned then
               if Entry_State.IO_Pending then Request.Reply.Error := Busy; return; end if;
               if not (if Request.Operation = Write_Data then Entry_State.Permissions.Write else Entry_State.Permissions.Read) then
                  Request.Reply.Error := Permission_Denied;
                  return;
               end if;
               Entry_State.IO_Pending := True;
               Request.Handle_Reserved := True;
            elsif not Entry_State.IO_Pending then
               return;
            end if;
            if Request.Operation = Write_Data then
               if State.Files.Nodes (Entry_State.Node).Kind = VFS.Character_Device then
                  IO.Console.Write (Request.Source (0 .. Natural (Request.Length) - 1), Count, Request.Reply.Error);
               else
                  VFS.Mounts.Write (State.Files, Entry_State.Node, Entry_State.Offset,
                    Request.Source (0 .. Natural (Request.Length) - 1), Count, Request.Reply.Error,
                    (if Async then Transport else (others => <>)));
                  if Request.Reply.Error = Success then Entry_State.Offset := Entry_State.Offset + U64 (Count); end if;
               end if;
            elsif Async then
               Read_Regular (Entry_State.Node, Entry_State.Offset, Request.Source (0 .. Natural (Request.Length) - 1),
                             Count, Request.Reply.Error);
            else
               VFS.Mounts.Read (State.Files, Entry_State.Node, Entry_State.Offset,
                 Request.Source (0 .. Natural (Request.Length) - 1), Count, Request.Reply.Error);
            end if;
            if Request.Reply.Error = Success then Request.Reply.Value := U64 (Count); end if;
            if Request.Operation = Write_Data then
               Entry_State.IO_Pending := False;
               Request.Handle_Reserved := False;
            elsif not Request.Owned then
               Copy_Read_Result (Request, Caller);
               Finish_Read (Request, Caller);
            end if;
         end;
      end;
   end Run_Call;

   procedure Run_IO with No_Return;
   procedure Run_IO is
      Legacy : constant Boolean := IO_Message.Token /= No_Request and then not IO_Message.Call.Owned;
   begin
      if Legacy then Locks.Acquire (Guard); end if;
      if IO_Message.Token = No_Request then Run_Call (Console_IO);
      else Run_Call (IO_Message.Call); end if;
      Worker.Active := False;
      if Legacy then Locks.Release (Guard); end if;
      HAL.Context.Switch_Kernel (Raw.Number (Worker_Frame'Address), Scheduler_Frame);
      HAL.Console.Panic ("resumed finished VFS continuation");
   end Run_IO;

   procedure Start_IO is
   begin
      HAL.Context.Start_Kernel (Raw.Number (Scheduler_Frame'Address), IO_Stack, Raw.Number (Run_IO'Address));
   end Start_IO;

   procedure Continue_IO is
   begin
      HAL.Context.Switch_Kernel (Raw.Number (Scheduler_Frame'Address), Worker_Frame);
   end Continue_IO;

   function IO_Ready return Boolean is
     (Block.Request_Signalled (Worker.Tickets (Worker.Waiting)) or else
      Block.Request_Timed_Out (Worker.Tickets (Worker.Waiting)));

   procedure Edit_File (Action : VFS.Mounts.File_Edit; Path : String;
                        New_Length : U64; Result : out Status) is
   begin
      if IO_Stack = 0 or else not Block.Can_Park_IO then
         VFS.Mounts.Edit_File (State.Files, Path, Action, New_Length, Result);
         return;
      end if;
      Result := Invalid_Argument;
      if Path'Length not in 1 .. VFS.Max_Path then return; end if;
      Result := Busy;
      if IO_Message.Token /= No_Request or else Wire.IO_Inbox.Count /= 0 or else Worker.Active then return; end if;
      Console_IO.Edit := Action;
      Console_IO.Path_Length := Path'Length;
      Console_IO.Path (1 .. Path'Length) := Path;
      Console_IO.Length := New_Length;
      Console_IO.Operation := Edit_Metadata;
      Worker := (Active => True, others => <>);
      Start_IO;
      while Worker.Active loop
         if not IO_Ready then Idle_Until_Interrupt; end if;
         if IO_Ready then Continue_IO; end if;
      end loop;
      Result := Console_IO.Reply.Error;
      if Result = IO_Error and then Worker.Write_Failed_On_IRQ and then State.Files.Root_Volume.Write_Fault then
         HAL.Console.Line ("AXIOM:EXT:IRQ-FAULT:PASS");
      end if;
   end Edit_File;

   procedure Prepare_Request (Request : in out Owner_Call; Operation : Request_Operation;
                              Reply : out Syscall.Return_Value) is
   begin
      Request.Operation := Operation;
      Request.IRQ_Completed := False;
      Request.Reply := (0, Success);
      Request.Phase := Preparing;
      Reply := (0, Would_Block);
   end Prepare_Request;

   procedure Begin_IO (Request : in out Owner_Call; Caller : in out Process.Process_Record;
                       Handle, Address, Length : U64; Writing : Boolean;
                       Reply : out Syscall.Return_Value; Handled : out Boolean) is
      Index : Natural;
   begin
      Request.Handle_Reserved := False;
      if Request.Owned then
         Handled := True;
         Reply := (0, Invalid_Argument);
         if Length > Max_IO_Length then return; end if;
         if Length = 0 then Reply.Error := Success; return; end if;
         if Writing then
            Copy_In (Caller, Address, Request.Source (0 .. Natural (Length) - 1), Reply.Error);
         else
            Prepare_Buffer (Caller, Address, Length, True, Reply.Error);
         end if;
         if Reply.Error /= Success then return; end if;
         Request.Handle := IO.Handle (Handle);
         Request.Address := Address;
         Request.Length := Length;
         Prepare_Request (Request, (if Writing then Write_Data else Read_Data), Reply);
         return;
      end if;
      Index := IO.Handles.Resolve (Caller.Handles, IO.Handle (Handle));
      Reply := (0, Unsupported);
      Handled := Index /= 0 and then
        VFS.Mounts.Uses_Device (State.Files, Caller.Handles.Entries (Index).Node, Block.Read'Access);
      if not Handled then return; end if;
      Reply.Error := Invalid_Argument;
      if Length > Max_IO_Length then return; end if;
      if Length = 0 then Reply.Error := Success; return; end if;
      Reply.Error := Permission_Denied;
      if not Memory.Virtual.Check_User (Caller.Space, Address, Length, not Writing) then return; end if;
      declare
         Entry_State : IO.Handle_Entry renames Caller.Handles.Entries (Index);
      begin
         Reply.Error := Permission_Denied;
         if not (if Writing then Entry_State.Permissions.Write else Entry_State.Permissions.Read) then return; end if;
         Reply.Error := Busy;
         if Entry_State.IO_Pending then return; end if;
         if Writing then
            Copy_In (Caller, Address, Request.Source (0 .. Natural (Length) - 1), Reply.Error);
         else
            Prepare_Buffer (Caller, Address, Length, True, Reply.Error);
         end if;
         if Reply.Error /= Success then return; end if;
         Request.Handle := IO.Handle (Handle);
         Request.Address := Address;
         Request.Length := Length;
         Entry_State.IO_Pending := True;
         Request.Handle_Reserved := True;
         Prepare_Request (Request, (if Writing then Write_Data else Read_Data), Reply);
      end;
   end Begin_IO;

   procedure Read_IO_Path (Caller : Process.Process_Record; Address, Path_Length : U64;
                           Path : out String; Length : out Natural; Result : out Status) is
      Buffer : Bytes (1 .. VFS.Max_Path);
   begin
      Length := 0;
      Result := Invalid_Argument;
      if Path_Length not in 1 .. U64 (Natural'Min (Buffer'Length, Path'Length)) then return; end if;
      Length := Natural (Path_Length);
      Copy_In (Caller, Address, Buffer (1 .. Length), Result);
      if Result /= Success then return; end if;
      for Index in 1 .. Length loop
         if Buffer (Index) = 0 then Result := Invalid_Argument; return; end if;
         Path (Path'First + Index - 1) := Character'Val (Buffer (Index));
      end loop;
   end Read_IO_Path;

   function Editing return Boolean is
     (Worker.Active and then IO_Message.Token /= No_Request and then IO_Message.Call.Operation = Edit_Metadata);

   procedure Begin_Open (Request : in out Owner_Call; Caller : in out Process.Process_Record;
                         Address, Path_Length, Mode : U64; Reply : out Syscall.Return_Value) is
      Handle : IO.Handle;
      Path : String (1 .. VFS.Max_Path);
      Length : Natural;
      Permissions : constant IO.Rights := ((Mode and 1) /= 0, (Mode and 2) /= 0);
   begin
      Reply := (0, Invalid_Argument);
      if Mode not in 1 .. 3 then return; end if;
      Read_IO_Path (Caller, Address, Path_Length, Path, Length, Reply.Error);
      if Reply.Error /= Success then return; end if;
      if not Request.Owned and then not Editing then
         IO.Handles.Open (Caller.Handles, State.Files, Path (1 .. Length), Permissions,
           Handle, Reply.Error, Block.Read'Access);
         if Reply.Error = Success then Reply.Value := U64 (Handle); end if;
         if Reply.Error /= Would_Block then return; end if;
      end if;
      Request.Path (1 .. Length) := Path (1 .. Length);
      Request.Path_Length := Length;
      Request.Permissions := Permissions;
      Prepare_Request (Request, Open_File, Reply);
   end Begin_Open;

   procedure Begin_Spawn (Request : in out Owner_Call; Caller : Process.Process_Record;
                          Address, Path_Length, Argument : U64; Reply : out Syscall.Return_Value) is
   begin
      Reply := (0, Unsupported);
      if not Request.Owned and then (Request.Shared or else IO_Stack = 0) then return; end if;
      Read_IO_Path (Caller, Address, Path_Length, Request.Path, Request.Path_Length, Reply.Error);
      if Reply.Error /= Success then return; end if;
      Request.Address := Argument;
      Request.Child := Process.Kernel_PID;
      Request.Tried := (others => False);
      Prepare_Request (Request, Load_Process, Reply);
   end Begin_Spawn;

   procedure Send_Message (Caller : Process.PID; Peer, Address, Length : U64;
                           Reply : out Syscall.Return_Value) is
      From : constant Natural := Process.Table.Resolve (Processes, Caller);
      Recipient : constant Process.PID := (if Peer = 0 then Processes.Entries (From).Parent else Process.PID (Peer));
      Target : constant Natural := Process.Table.Resolve (Processes, Recipient);
   begin
      Reply := (0, Invalid_Argument);
      if Length not in 1 .. Process.Max_Message then return; end if;
      Reply.Error := Bad_Handle;
      if Target = 0 or else Processes.Entries (Target).State not in Process.Ready | Process.Running | Process.Blocked then
         return;
      end if;
      Reply.Error := Permission_Denied;
      if Processes.Entries (From).Parent /= Recipient and then Processes.Entries (Target).Parent /= Caller then
         return;
      end if;
      declare
         Inbox : Process.Mailbox renames Processes.Entries (Target).Inbox;
         Payload : Bytes (1 .. Natural (Length));
      begin
         Reply.Error := Would_Block;
         if Inbox.Length /= 0 then return; end if;
         Copy_In (Processes.Entries (From), Address, Payload, Reply.Error);
         if Reply.Error /= Success then return; end if;
         Inbox.Payload (Payload'Range) := Payload;
         Inbox.Sender := Caller;
         Inbox.Length := Payload'Length;
         Reply.Value := Length;
      end;
   end Send_Message;

   procedure Stage_Message (Request : in out Owner_Call; Caller : Process.Process_Record;
                            Reply : out Syscall.Return_Value) is
      Length : constant U64 := Request.Arg2;
      Sender : Process_Endpoint renames Local_Endpoint (Request.Caller).all;
   begin
      if Sender.Id /= Request.Caller or else Sender.Phase /= Live then
         HAL.Console.Panic ("invalid IPC sender endpoint");
      end if;
      Reply := (0, Invalid_Argument);
      if Length not in 1 .. Process.Max_Message then return; end if;
      Request.Peer := (if Request.Arg0 = 0 then Sender.Parent else Process.PID (Request.Arg0));
      Reply.Error := Bad_Handle;
      if Process.Table.Slot_Of (Request.Peer) not in Children'Range then return; end if;
      Prepare_Owned_Buffer (Caller, Process.Table.Slot_Of (Request.Caller), Request.Arg1, Length, False, Reply.Error);
      if Reply.Error /= Success then return; end if;
      User_Copy.Read (Caller.Space, Request.Arg1, Request.Mail.Payload (1 .. Natural (Length)), Reply.Error);
      if Reply.Error /= Success then return; end if;
      Request.Mail.Length := Natural (Length);
      Request.Mail.Sender := Request.Caller;
      Request.Sender_Parent := Sender.Parent;
      Request.Operation := Deliver_Message;
   end Stage_Message;

   procedure Deliver (Request : in out Owner_Call; CPU : SMP.CPU_Index) is
      Target : Process_Endpoint renames Local_Endpoint (Request.Peer).all;
   begin
      Request.Reply := (0, Bad_Handle);
      if Target.Id /= Request.Peer or else Target.Phase /= Live then return; end if;
      Request.Reply.Error := Permission_Denied;
      if Request.Sender_Parent /= Request.Peer and then Target.Parent /= Request.Caller then return; end if;
      Request.Reply.Error := Would_Block;
      if Target.Inbox.Length /= 0 then return; end if;
      Target.Inbox := Request.Mail;
      Request.Reply := (U64 (Request.Mail.Length), Success);
      Owner_IPC := True;
      if CPU /= Memory_Owner (Request.Caller) then Remote_Owner_IPC := True; end if;
   end Deliver;

   procedure Receive_Message (Caller : Process.Process_Record; Inbox : in out Process.Mailbox; Address, Capacity : U64;
                              Reply : out Syscall.Return_Value; Owned_Slot : Natural := 0) is
      Header_Length : constant := 8;
      Buffer : Bytes (1 .. Header_Length + Inbox.Length);
      Sender : U64 := U64 (Inbox.Sender);
   begin
      Reply := (0, Would_Block);
      if Inbox.Length = 0 then return; end if;
      Reply.Error := Invalid_Argument;
      if Capacity < U64 (Buffer'Length) then return; end if;
      for Index in 1 .. Header_Length loop
         Buffer (Index) := U8 (Sender and 255);
         Sender := Sender / 256;
      end loop;
      Buffer (Header_Length + 1 .. Buffer'Last) := Inbox.Payload (1 .. Inbox.Length);
      if Owned_Slot = 0 then
         Copy_Out (Caller, Address, Buffer, Reply.Error);
      else
         Prepare_Owned_Buffer (Caller, Owned_Slot, Address, U64 (Buffer'Length), True, Reply.Error);
         if Reply.Error = Success then User_Copy.Write (Caller.Space, Address, Buffer, Reply.Error); end if;
      end if;
      if Reply.Error = Success then
         Inbox := (others => <>);
         Reply.Value := U64 (Buffer'Length);
      end if;
   end Receive_Message;

   procedure Begin_Edit (Request : in out Owner_Call; Caller : Process.Process_Record;
                         Number, Address, Path_Length, New_Length : U64; Reply : out Syscall.Return_Value) is
   begin
      Reply := (0, Permission_Denied);
      if not Caller.May_Edit_Files then return; end if;
      Read_IO_Path (Caller, Address, Path_Length, Request.Path, Request.Path_Length, Reply.Error);
      if Reply.Error /= Success then return; end if;
      Request.Edit := (case Number is when 21 => VFS.Mounts.Create,
                                      when 22 => VFS.Mounts.Grow, when others => VFS.Mounts.Remove);
      Request.Handle := IO.Invalid_Handle;
      Request.Length := New_Length;
      Prepare_Request (Request, Edit_Metadata, Reply);
   end Begin_Edit;

   procedure Leave_Root is
   begin
      HAL.MMU.Activate ((if Private_Online then Views.Idle_Root (Owner_Views (This_CPU)) else Kernel_Root));
      HAL.CPU.Fence;
      Wire.CPUs (This_CPU).Active_Root := 0;
   end Leave_Root;

   procedure Publish_Root (Slot : Positive; Root : U64) is
      Local : CPU_Control renames Local_Control.all;
      CPU : constant SMP.CPU_Index := This_CPU;
      Active : U64 := Root;
   begin
      Locks.Acquire (Wire.Roots (Slot).Lock);
      if Private_Online then
         Active := Views.Bind (Owner_Views (CPU), Root);
         if not Local.Dispatch_View_Checked then Verify_View (Active, CPU); end if;
      end if;
      HAL.MMU.Activate (Active);
      if Private_Online and then not Local.Dispatch_View_Checked then
         if Local_Private.Cookie /= Cookie_For (CPU) then HAL.Console.Panic ("process view lost private state"); end if;
         Local.Dispatch_View_Checked := True;
      end if;
      Wire.CPUs (This_CPU).Active_Root := Root;
      Locks.Release (Wire.Roots (Slot).Lock);
   end Publish_Root;

   procedure Resume_Root (Slot : Positive) is
   begin
      Wire.Roots (Slot).Revoking := False;
      Locks.Release (Wire.Roots (Slot).Lock);
   end Resume_Root;

   function Quiesce (Slot : Positive; Root : U64) return Boolean is
      Start : constant U64 := HAL.Clock.Now;
   begin
      Locks.Acquire (Wire.Roots (Slot).Lock);
      Wire.Roots (Slot).Revoking := True;
      HAL.CPU.Fence;
      for CPU in SMP.CPU_Index loop
         while Wire.CPUs (CPU).Active_Root = Root loop
            exit when HAL.Interrupts.Send_Shootdown (U64 (CPU), State.CPUs.CPUs (CPU).Hardware_Id);
            if HAL.Clock.Now - Start >= 5_000_000 then Resume_Root (Slot); return False; end if;
            HAL.CPU.Pause;
         end loop;
      end loop;
      for Peer of Wire.CPUs loop
         while Peer.Active_Root = Root loop
            if HAL.Clock.Now - Start >= 5_000_000 then Resume_Root (Slot); return False; end if;
            HAL.CPU.Pause;
         end loop;
      end loop;
      HAL.CPU.Fence;
      return True;
   end Quiesce;

   function Least_Loaded (CPU : SMP.CPU_Index) return SMP.CPU_Index is
      Destination : SMP.CPU_Index := CPU;
      Best_Load : Natural := Wire.CPUs (CPU).Assigned + Wire.Inboxes (CPU).Admissions.Count;
   begin
      for Peer in 0 .. Serving_CPUs - 1 loop
         declare Load : constant Natural := Wire.CPUs (Peer).Assigned + Wire.Inboxes (Peer).Admissions.Count;
         begin
            if Load < Best_Load or else (Load = Best_Load and then
              SMP.Topology.Distance_Rank (State.CPUs, CPU, Peer) < SMP.Topology.Distance_Rank (State.CPUs, CPU, Destination)) then
               Destination := Peer;
               Best_Load := Load;
            end if;
         end;
      end loop;
      return Destination;
   end Least_Loaded;

   procedure Reset_Context (Task_State : in out Thread; Id : Process.PID; CPU : SMP.CPU_Index;
                            Owner : Thread_Id; Argument : U64) is
   begin
      Task_State.Id := Id;
      Task_State.CPU := CPU;
      Task_State.Owner := Owner;
      Task_State.Argument := Argument;
      Task_State.Entity := Fair.No_Entity;
      Task_State.Generation := 0;
      Task_State.Migrated_At := 0;
      Task_State.Root := 0;
      Task_State.Waiting_Child := Process.Kernel_PID;
      Task_State.Waiting_For := 0;
      Task_State.Joining := 0;
      Task_State.Saved := False;
      Task_State.Interrupted := False;
      Task_State.Retried_Fault_Page := U64'Last;
      Task_State.Failed_Miss_Page := U64'Last;
      Initialize_Extended (Task_State.Execution);
   end Reset_Context;

   procedure Grant_Next (Group : in out Thread_Group; Index : Mutex_Id) is
      Mutex : User_Mutex renames Group.Mutexes (Index);
   begin
      if Mutex.Count = 0 then Mutex.Owner := 0; return; end if;
      Mutex.Owner := Mutex.Waiting (1);
      Mutex.Count := Mutex.Count - 1;
      for Index in 1 .. Mutex.Count loop
         Mutex.Waiting (Index) := Mutex.Waiting (Index + 1);
      end loop;
      Mutex.Waiting (Mutex.Count + 1) := 0;
      Kick (Group.Threads (Mutex.Owner).Context.CPU);
   end Grant_Next;

   procedure Release_Owned (Group : in out Thread_Group; Owner : Thread_Id) is
   begin
      for Index in Group.Mutexes'Range loop
         if Group.Mutexes (Index).Owner = Owner then Grant_Next (Group, Index); end if;
      end loop;
   end Release_Owned;

   procedure Use_Mutex (Group : in out Thread_Group; Local : in out CPU_Control;
                        Index : Mutex_Id; Acquire : Boolean; Result : out Status) is
      Mutex : User_Mutex renames Group.Mutexes (Index);
   begin
      Result := Success;
      if not Acquire then
         if Mutex.Owner = Local.Current_Thread then Grant_Next (Group, Index);
         else Result := Permission_Denied; end if;
      elsif Mutex.Owner = 0 then Mutex.Owner := Local.Current_Thread;
      elsif Mutex.Owner = Local.Current_Thread then Result := Invalid_Argument;
      elsif Mutex.Count = Mutex.Waiting'Length then Result := No_Space;
      else
         Mutex.Count := Mutex.Count + 1;
         Mutex.Waiting (Mutex.Count) := Local.Current_Thread;
         Local.Wait_Mutex := Index;
         Group.Parks := Group.Parks + 1;
         Result := Would_Block;
      end if;
   end Use_Mutex;

   procedure Create_Thread (Slot : Positive; Process_Id : Process.PID;
                            Root, Entry_Point, Argument : U64; Preferred_CPU : SMP.CPU_Index;
                            Reply : out Syscall.Return_Value; Resident : Boolean) is
      Physical : U64;
      Rights : Memory.Virtual.Permissions;
   begin
      Reply := (0, Permission_Denied);
      if not Memory.Virtual.Valid_Range (Entry_Point, 1, True) or else
        (Resident and then Entry_Point >= Memory.Spaces.User_First) then
         return;
      end if;
      HAL.MMU.Query_Page (Root, Entry_Point, Physical, Rights, Reply.Error);
      if Reply.Error /= Success or else not Rights.User or else not Rights.Executable then
         Reply := (0, Permission_Denied);
         return;
      end if;
      if Resident then
         declare Owned : Group_Owner renames Local_Endpoint (Process_Id).Group;
         begin
            if Owned.Members (1).Phase = New_Member then
               Owned.Members (1).Phase := Active_Member;
               Owned.Live := 1;
            end if;
            for Id in 2 .. Serving_CPUs * 2 loop
               declare Member : Group_Member renames Owned.Members (Id);
                  Generation : U32 := Member.Generation;
               begin
                  if Member.Phase = New_Member or else
                    (Member.Phase = Reaped_Member and then Generation /= U32'Last) then
                     if not Quiesce (Slot, Root) then Reply := (0, Timed_Out); return; end if;
                     Memory.Spaces.Allocate_Stack (Pages_For (Root).all, Processes.Entries (Slot).Space, Root,
                                                  Stack_Top (Id - 1) - Stack_Size, Stack_Size, Reply.Error);
                     Resume_Root (Slot);
                     if Reply.Error /= Success then return; end if;
                     if Member.Phase = Reaped_Member then Generation := Generation + 1; end if;
                     Member := (Phase => Active_Member, Generation => Generation, others => <>);
                     Owned.Live := Owned.Live + 1;
                     Post_Admission (Least_Loaded (Preferred_CPU),
                        (Id => Process_Id, Number => Id, Generation => Generation, Root => Root, Entry_Point => Entry_Point,
                         Argument => Argument, Stack => Stack_Top (Id - 1), others => <>));
                     Reply := (U64 (Generation) * 256 + U64 (Id), Success);
                     return;
                  end if;
               end;
            end loop;
         end;
      else
         declare Group : Thread_Group renames Groups (Slot);
         begin
            for Id in 2 .. Group.Limit loop
               if Group.Threads (Id).State = Unused then
                  declare Context : constant Thread_Access := Group.Workers (Id - 1)'Access;
                     Destination : constant SMP.CPU_Index := (Id - 1) / 2;
                  begin
                     Reset_Context (Context.all, Process_Id, Destination, Id, Argument);
                     Context.Stack := Stack_Top (Id - 1);
                     Group.Threads (Id) := (State => Pending, Context => Context, Entry_Point => Entry_Point, others => <>);
                     Group.Live := Group.Live + 1;
                     Kick (Destination);
                     Reply := (U64 (Id), Success);
                     return;
                  end;
               end if;
            end loop;
         end;
      end if;
      Reply := (0, No_Space);
   end Create_Thread;

   procedure Join_Thread (Group : in out Thread_Group; Local : in out CPU_Control;
                         Handle : U64; Reply : out Syscall.Return_Value) is
      Index : constant Natural := Natural (Handle mod 256);
      Peer : Thread_Id;
   begin
      Reply := (0, Invalid_Argument);
      if Index = 0 or else Index > Group.Limit then return; end if;
      Peer := Index;
      declare Target : Thread_Control renames Group.Threads (Index);
      begin
      if Target.State in Unused | Collected or else U64 (Target.Generation) /= Handle / 256 then
         Reply := (0, Not_Found);
      elsif Target.Joiner /= 0 then Reply := (0, Busy);
      else
         while Peer /= 0 loop
            if Peer = Local.Current_Thread then Reply := (0, Invalid_Argument); return; end if;
            Peer := Group.Threads (Peer).Join_Target;
         end loop;
         if Target.State = Finished then
            Reply := (U64 (Target.Code), Success);
            Target.State := Collected;
         else
            Target.Joiner := Local.Current_Thread;
            Group.Threads (Local.Current_Thread).Join_Target := Index;
            Local.Wait_Thread := Index;
            Group.Joins := Group.Joins + 1;
            Reply := (0, Would_Block);
         end if;
      end if;
      end;
   end Join_Thread;

   procedure Start_Group (Local : in out CPU_Control) is
   begin
      Local.Current_Task.Owner := 1;
      Local.Current_Thread := 1;
      Local.Shared_Run := True;
   end Start_Group;

   procedure Perform_VM (Slot : Positive; Number, Address, Length, Flags : U64;
                         Shared : Boolean; Reply : out Syscall.Return_Value) is
      Caller : Process.Process_Record renames Processes.Entries (Slot);
      Root : constant U64 := Caller.Hardware_Root;
      Rights : Memory.Virtual.Permissions;
   begin
      Reply := (0, Invalid_Argument);
      if Number /= 8 and then (Flags > (if Number = 7 then 15 else 7) or else
        (Flags and 1) = 0 or else (Shared and then (Flags and 4) /= 0)) then
         return;
      end if;
      if not Quiesce (Slot, Root) then
         Reply.Error := Timed_Out;
         return;
      end if;
      if Number = 8 then
         Memory.Spaces.Release (Pages_For (Root).all, Caller.Space, Root, Address, Length, Reply.Error);
      else
         Rights := (True, (Flags and 2) /= 0, (Flags and 4) /= 0, True, False);
         if Number = 7 then
            Memory.Spaces.Allocate (Pages_For (Root).all, Caller.Space, Root, Address, Length, Rights,
                                    Reply.Error, Deferred => (Flags and 8) /= 0);
            Reply.Value := Address;
         else
            Memory.Spaces.Protect (Pages_For (Root).all, Caller.Space, Root, Address, Length, Rights, Reply.Error);
         end if;
      end if;
      Resume_Root (Slot);
   end Perform_VM;

   procedure Perform_User_Call (Request : in out Owner_Call; Slot : Positive; Reply_CPU : SMP.CPU_Index) is
      Caller : Process.Process_Record renames Processes.Entries (Slot);
      Number : constant U64 := Request.Number;
      A0 : constant U64 := Request.Arg0;
      A1 : constant U64 := Request.Arg1;
      A2 : constant U64 := Request.Arg2;
      Reply : Syscall.Return_Value := (0, Invalid_Argument);
      Handled : Boolean;
      procedure Invoke is
      begin
         Dispatcher.Invoke (Processes, Request.Caller, State.Files, Number,
                            (A0, A1, A2, others => 0), Reply, Parked => Request.Owned);
      end Invoke;
   begin
      case Number is
         when 1 | 2 =>
            Handled := False;
            if Request.Owned or else IO_Stack /= 0 then
               Begin_IO (Request, Caller, A0, A1, A2, Number = 2, Reply, Handled);
            end if;
            if not Handled then Invoke; end if;
         when 3 =>
            if Request.Owned or else IO_Stack /= 0 then Begin_Open (Request, Caller, A0, A1, A2, Reply);
            elsif Worker.Active then Reply.Error := Busy;
            else Invoke; end if;
         when 4 | 14 .. 16 => Prepare_Request (Request, Handle_Call, Reply);
         when 5 => Begin_Spawn (Request, Caller, A0, A1, A2, Reply);
         when 7 | 8 | 13 => Perform_VM (Slot, Number, A0, A1, A2, Request.Shared, Reply);
         when 9 =>
            if Request.Owned then Stage_Message (Request, Caller, Reply);
            elsif Request.Shared then Reply.Error := Unsupported;
            else Send_Message (Request.Caller, A0, A1, A2, Reply); end if;
         when 10 =>
            if Request.Shared and then not Request.Owned then Reply.Error := Unsupported;
            elsif A2 = 0 then
               if Request.Owned then
                  Receive_Message (Caller, Local_Endpoint (Request.Caller).Inbox, A0, A1, Reply, Owned_Slot => Slot);
               else
                  Receive_Message (Caller, Caller.Inbox, A0, A1, Reply);
               end if;
            end if;
         when 19 =>
            Create_Thread (Slot, Request.Caller, Caller.Hardware_Root, A0, A1, Reply_CPU, Reply, Request.Owned);
         when 21 .. 23 =>
            if Request.Owned or else IO_Stack /= 0 then Begin_Edit (Request, Caller, Number, A0, A1, A2, Reply);
            elsif Worker.Active then Reply.Error := Busy;
            else Invoke; end if;
         when others => HAL.Console.Panic ("invalid user owner call");
      end case;
      Request.Reply := Reply;
   end Perform_User_Call;

   function Dispatch (Number, A0, A1, A2 : U64) return U64
     with Export, Convention => C, External_Name => "axiom_user_dispatch";
   function Dispatch (Number, A0, A1, A2 : U64) return U64 is
      Reply : Syscall.Return_Value;
      Local : CPU_Control renames Local_Control.all;
      Current : constant Process.PID := Local.Current;
      Index : Natural;
      Root : constant U64 := Wire.CPUs (This_CPU).Active_Root;
      Rights : Memory.Virtual.Permissions;
      procedure Submit_User_Call is
         Request : Owner_Call renames Local.Current_Task.Request;
      begin
         if Request.Phase /= Vacant then HAL.Console.Panic ("busy syscall continuation"); end if;
         Request.Caller := Current;
         Request.Number := Number;
         Request.Arg0 := A0;
         Request.Arg1 := A1;
         Request.Arg2 := A2;
         Request.Shared := Local.Shared_Run;
         Request.Owned := Local.Resident_Run;
         if Request.Owned then
            Prepare_Request (Request, User_Call, Reply);
         else
            Perform_User_Call (Request, Index, This_CPU);
            Reply := Request.Reply;
         end if;
         Local.Wait_Reply := Request.Phase = Preparing;
      end Submit_User_Call;
   begin
      Reply := (0, Invalid_Argument);
      Leave_Root;
      if Root = 0 or else Local.Current_Task = null or else Local.Current_Task.Id /= Current then
         HAL.Console.Panic ("invalid syscall context");
      end if;
      Local.Current_Task.Retried_Fault_Page := U64'Last;
      Local.Current_Task.Failed_Miss_Page := U64'Last;
      if Local.Resident_Run and then (Number in 6 | 9 | 10 or else (Local.Shared_Run and then Number in 17 | 18 | 20)) then
         Submit_User_Call;
         return HAL.Context.Parked;
      end if;
      Locks.Acquire (Guard);
      Index := Process.Table.Resolve (Processes, Current);
      if Index = 0 then HAL.Console.Panic ("invalid syscall context"); end if;
      if Local.Shared_Run and then Number = 0 then
         Local.Thread_Exited := True;
         if not Local.Resident_Run then Release_Owned (Groups (Index), Local.Current_Thread); end if;
         Locks.Release (Guard);
         HAL.Context.Leave_User (A0 mod 2 ** 32);
      end if;
      case Number is
         when 0 =>
            if Local.Resident_Run then
               Local.Thread_Exited := True;
               Locks.Release (Guard);
               HAL.Context.Leave_User (A0 mod 2 ** 32);
            end if;
            Dispatcher.Invoke (Processes, Current, State.Files, Number, (A0, A1, A2, others => 0), Reply);
         when 1 .. 3 | 5 | 7 .. 10 | 13 | 21 .. 23 =>
            Submit_User_Call;
         when 4 | 14 .. 16 =>
            if Local.Resident_Run then Submit_User_Call;
            else Dispatcher.Invoke (Processes, Current, State.Files, Number, (A0, A1, A2, others => 0), Reply); end if;
         when 6 =>
            if Local.Shared_Run then
               Reply.Error := Unsupported;
            else
               Dispatcher.Invoke (Processes, Current, State.Files, Number, (A0, A1, A2, others => 0), Reply);
               if Reply.Error = Would_Block then Local.Wait_Child := Process.PID (A0); end if;
            end if;
         when 11 => Reply := (HAL.Clock.Now, Success);
         when 12 => Local.Yielding := True;
         when 17 | 18 =>
            if not Local.Shared_Run then Reply.Error := Unsupported;
            elsif A0 in 1 .. U64 (Mutex_Id'Last) then
               Use_Mutex (Groups (Index), Local, Mutex_Id (A0), Number = 17, Reply.Error);
            end if;
         when 19 =>
            if Local.Resident_Run and then not Local.Shared_Run and then A2 = 0 and then
              A0 < Memory.Spaces.User_First and then Memory.Virtual.Valid_Range (A0, 1, True) then
               declare
                  Physical : U64;
               begin
                  Locks.Acquire (Wire.Roots (Index).Lock);
                  HAL.MMU.Query_Page (Root, A0, Physical, Rights, Reply.Error);
                  Locks.Release (Wire.Roots (Index).Lock);
                  if Reply.Error = Success and then Rights.User and then Rights.Executable then
                     Start_Group (Local);
                  else
                     Reply.Error := Permission_Denied;
                  end if;
               end;
            end if;
            if Local.Shared_Run and then A2 = 0 then
               Submit_User_Call;
            elsif not Local.Resident_Run then Reply.Error := Unsupported;
            elsif A2 = 0 then Reply.Error := Permission_Denied; end if;
         when 20 =>
            if not Local.Shared_Run then Reply.Error := Unsupported;
            else Join_Thread (Groups (Index), Local, A0, Reply);
            end if;
         when 24 =>
            if not Local.Shared_Run then Reply.Error := Unsupported;
            elsif A0 < U64 ((if Local.Resident_Run then Serving_CPUs else Groups (Index).CPU_Count)) then
               if A0 = U64 (This_CPU) then Reply := (A0, Success);
               else Local.Move_To := CPU_Request (A0);
               end if;
            end if;
         when others =>
            Dispatcher.Invoke (Processes, Current, State.Files, Number,
                                (A0, A1, A2, others => 0), Reply);
      end case;
      if Local.Wait_Mutex /= 0 or else Local.Wait_Thread /= 0 or else Local.Wait_Reply or else
        Local.Wait_Child /= Process.Kernel_PID or else Local.Move_To /= No_CPU or else Local.Yielding then
         Locks.Release (Guard);
         return HAL.Context.Parked;
      end if;
      if Number = 0 and then Reply.Error = Success then
         Locks.Release (Guard);
         HAL.Context.Leave_User (A0);
      end if;
      Locks.Release (Guard);
      Publish_Root (Index, Root);
      return Encode (Reply);
   end Dispatch;
   procedure User_Fault (Address, Cause : U64)
     with Export, Convention => C, External_Name => "axiom_user_fault", No_Return;
   procedure User_Fault (Address, Cause : U64) is
      S : Status;
      Local : CPU_Control renames Local_Control.all;
   begin
      Leave_Root;
      Locks.Acquire (Guard);
      HAL.Console.Put ("AXIOM:USER:FAULT address="); HAL.Console.Hex (Address);
      HAL.Console.Put (" cause="); HAL.Console.Hex (Cause); HAL.Console.Line ("");
      Local.Faulted := True;
      Local.Fault_Address := Address;
      if not Local.Shared_Run and then not Local.Resident_Run then
         Process.Table.Exit_Process (Processes, Local.Current, State.Files, 128, S);
      elsif Local.Shared_Run and then not Local.Resident_Run then
         Release_Owned (Groups (Process.Table.Resolve (Processes, Local.Current)), Local.Current_Thread);
      end if;
      Locks.Release (Guard);
      HAL.Context.Leave_User (128);
   end User_Fault;

   function User_Memory_Fault (Address, Cause : U64) return U64
     with Export, Convention => C, External_Name => "axiom_user_memory_fault";
   function User_Memory_Fault (Address, Cause : U64) return U64 is
      use type HAL.Context.Data_Fault;
      Access_Type : constant HAL.Context.Data_Fault := HAL.Context.Decode_Data_Fault (Cause);
      Local : CPU_Control renames Local_Control.all;
      Root : constant U64 := Wire.CPUs (This_CPU).Active_Root;
      Page : constant U64 := Address - Address mod Page_Size;
      Write : constant Boolean := Access_Type = HAL.Context.Write_Miss;
      Slot, Index : Natural;
      Physical : U64;
      Rights : Memory.Virtual.Permissions;
      S : Status := Permission_Denied;
   begin
      if Root = 0 or else Local.Current_Task = null or else Access_Type = HAL.Context.Other_Fault then
         User_Fault (Address, Cause);
      end if;
      Leave_Root;
      Locks.Acquire (Guard);
      Slot := Process.Table.Resolve (Processes, Local.Current);
      if Slot /= 0 then
         Locks.Acquire (Wire.Roots (Slot).Lock);
         declare Space : Memory.Virtual.Address_Space renames Processes.Entries (Slot).Space;
         begin
            Index := Memory.Virtual.Lookup (Space, Address);
            if Index /= 0 and then Space.Entries (Index).Deferred and then
              Memory.Virtual.Check_User (Space, Address, 1, Write) then
               declare
                  Task_State : Thread renames Local.Current_Task.all;
                  Mapping : Memory.Virtual.Mapping renames Space.Entries (Index);
                  Backing : constant U64 := Memory.Virtual.Backing_Address (Mapping, Page - Mapping.Virtual_Base);
               begin
                  if Backing = 0 then
                     if Task_State.Failed_Miss_Page = Page then
                        S := Task_State.Failed_Miss_Result;
                     elsif Local.Resident_Run then
                        declare
                           Request : Owner_Call renames Task_State.Request;
                           Reply : Syscall.Return_Value;
                        begin
                           if Request.Phase /= Vacant then HAL.Console.Panic ("busy fault continuation"); end if;
                           Request.Caller := Local.Current;
                           Request.Address := Address;
                           Request.Write_Miss := Write;
                           Prepare_Request (Request, Resolve_Miss, Reply);
                           Local.Wait_Reply := True;
                        end;
                        Task_State.Retried_Fault_Page := U64'Last;
                        Locks.Release (Wire.Roots (Slot).Lock);
                        Locks.Release (Guard);
                        return 1;
                     else
                        Locks.Release (Wire.Roots (Slot).Lock);
                        Prepare_Buffer (Processes.Entries (Slot), Address, 1, Write, S);
                        Locks.Acquire (Wire.Roots (Slot).Lock);
                     end if;
                     Task_State.Retried_Fault_Page := U64'Last;
                  elsif Task_State.Retried_Fault_Page /= Page or else Task_State.Retried_Fault_Access /= Access_Type then
                     HAL.MMU.Query_Page (Root, Page, Physical, Rights, S);
                     if S /= Success or else Physical /= Backing or else not Rights.User or else
                       not Rights.Readable or else (Write and then not Rights.Writable) then
                        S := Permission_Denied;
                     else
                        Task_State.Retried_Fault_Page := Page;
                        Task_State.Retried_Fault_Access := Access_Type;
                     end if;
                  end if;
                  Task_State.Failed_Miss_Page := U64'Last;
               end;
            end if;
         end;
         Locks.Release (Wire.Roots (Slot).Lock);
      end if;
      Locks.Release (Guard);
      if S /= Success then
         if S = Out_Of_Memory then HAL.Console.Line ("AXIOM:USER:FAULT-OOM"); end if;
         User_Fault (Address, Cause);
      end if;
      Publish_Root (Slot, Root);
      return 0;
   end User_Memory_Fault;
   procedure Kernel_Fault with Export, Convention => C,
     External_Name => "axiom_kernel_fault", No_Return;
   procedure Kernel_Fault is
   begin HAL.Console.Panic ("unhandled kernel exception"); end Kernel_Fault;

   procedure Suspend_User (Frame, Size : U64; Shootdown : Boolean;
                           Reason : U64 := HAL.Context.Preempted) with No_Return;
   procedure Suspend_User (Frame, Size : U64; Shootdown : Boolean;
                           Reason : U64 := HAL.Context.Preempted) is
      Local : CPU_Control renames Local_Control.all;
   begin
      if Local.Active_Frame = 0 or else Wire.CPUs (This_CPU).Active_Root = 0 or else
        Size = 0 or else Size > HAL.Context.Max_User_Frame then
         HAL.Console.Panic ("invalid preemption trap frame");
      end if;
      if Shootdown then
         declare Summary : CPU_Summary renames Wire.CPUs (This_CPU);
         begin Summary.Shootdown_Count := Summary.Shootdown_Count + 1; end;
      end if;
      Leave_Root;
      Raw.Copy (Local.Active_Frame, Frame, Size);
      HAL.Context.Leave_User (Reason);
   end Suspend_User;

   procedure User_Tick (Frame, Size : U64)
     with Export, Convention => C, External_Name => "axiom_user_tick", No_Return;
   procedure User_Tick (Frame, Size : U64) is
   begin
      HAL.Timer.Acknowledge;
      Suspend_User (Frame, Size, False);
   end User_Tick;

   procedure User_Shootdown (Frame, Size : U64)
     with Export, Convention => C, External_Name => "axiom_user_shootdown", No_Return;
   procedure User_Shootdown (Frame, Size : U64) is
      Local : CPU_Control renames Local_Control.all;
   begin
      Suspend_User (Frame, Size, Wire.Roots (Process.Table.Slot_Of (Local.Current)).Revoking);
   end User_Shootdown;

   procedure User_Block_Ready (Frame, Size : U64)
     with Export, Convention => C, External_Name => "axiom_user_block_ready", No_Return;
   procedure User_Block_Ready (Frame, Size : U64) is
   begin
      Suspend_User (Frame, Size, False, HAL.Context.Device_Ready);
   end User_Block_Ready;

   procedure Park_User (Frame, Size : U64)
     with Export, Convention => C, External_Name => "axiom_user_park", No_Return;
   procedure Park_User (Frame, Size : U64) is
      Local : CPU_Control renames Local_Control.all;
   begin
      if Local.Active_Frame = 0 or else
        (Local.Wait_Mutex = 0 and then Local.Wait_Thread = 0 and then not Local.Wait_Reply and then
         Local.Wait_Child = Process.Kernel_PID and then Local.Move_To = No_CPU and then not Local.Yielding) or else
        Size = 0 or else Size > HAL.Context.Max_User_Frame then
         HAL.Console.Panic ("invalid parked trap frame");
      end if;
      Raw.Copy (Local.Active_Frame, Frame, Size);
      HAL.Context.Leave_User (HAL.Context.Parked);
   end Park_User;

   procedure Protect_Kernel (Pages : in out Memory.Physical.Allocator; Root : U64; Result : out Status) is
      procedure Region (First, Last : U64; W, X : Boolean) is
         P : U64 := First;
      begin
         while P < Last loop
            HAL.MMU.Map_Page (Pages, Root, P, P,
              (True, W, X, False, False), Result);
            exit when Result /= Success;
            P := P + Page_Size;
         end loop;
      end Region;
   begin
      Region (Raw.Number (Text_Start'Address), Raw.Number (Text_End'Address), False, True);
      if Result /= Success then return; end if;
      Region (Raw.Number (RO_Start'Address), Raw.Number (RO_End'Address), False, False);
      if Result /= Success then return; end if;
      Region (Raw.Number (Data_Start'Address), Raw.Number (Data_End'Address), True, False);
      if Result /= Success then return; end if;
      for Address of U64_Array'(Drivers.Virtio_Block.Common_Address,
                                Drivers.Virtio_Block.Notify_Address,
                                Drivers.Virtio_Block.Config_Address,
                                Drivers.Virtio_Block.Interrupt_Table_Address,
                                Drivers.Virtio_Block.Interrupt_Status_Address,
                                Devices.Entropy_Config_Address,
                                Drivers.Virtio_Entropy.Common_Address,
                                Drivers.Virtio_Entropy.Notify_Address,
                                Drivers.Virtio_Entropy.Interrupt_Table_Address,
                                Drivers.Virtio_Entropy.Interrupt_Status_Address,
                                HAL.Interrupts.Block_Controller_Address) loop
         if Address /= 0 then
            HAL.MMU.Map_Page (Pages, Root, Address / Page_Size * Page_Size,
              Address / Page_Size * Page_Size, (True, True, False, False, True), Result);
            if Result /= Success then return; end if;
         end if;
      end loop;
   end Protect_Kernel;

   procedure Check_High_Translation (Info : Boot.Protocol.Boot_Info) is
      Address : constant U64 := 2 ** 39 + Page_Size;
      Pattern : constant U64 := 16#A67F_481D_9B52_CE30#;
      Backing, Root, Observed : U64;
      S : Status;
   begin
      Memory.Physical.Allocate (State.Pages, 1, Page_Size, Memory.Physical.Kernel, Backing, S);
      if S /= Success then HAL.Console.Panic ("high translation backing"); end if;
      HAL.MMU.Create (State.Pages, Info, Root, S, Identity_Hole => Owner_Backing);
      if S /= Success then HAL.Console.Panic ("high translation root"); end if;
      Protect_Kernel (State.Pages, Root, S);
      if S /= Success then HAL.Console.Panic ("high translation protection"); end if;
      HAL.MMU.Map_Page (State.Pages, Root, Address, Backing,
        (True, True, False, False, False), S);
      if S /= Success then HAL.Console.Panic ("high translation map"); end if;
      HAL.MMU.Activate (Root);
      Raw.Store64 (Address, Pattern);
      Observed := Raw.Load64 (Backing);
      HAL.MMU.Activate (Kernel_Root);
      if Observed /= Pattern then HAL.Console.Panic ("high translation mismatch"); end if;
      HAL.MMU.Destroy (State.Pages, Root);
      Memory.Physical.Release (State.Pages, Backing, 1, S);
      if S /= Success then HAL.Console.Panic ("high translation release"); end if;
      HAL.Console.Line ("AXIOM:MMU:HIGH:PASS");
   end Check_High_Translation;

   procedure Check_Fragmented_Mapping (Arena : in out Memory.Physical.Allocator) is
      Base : constant U64 := Memory.Spaces.User_First + 2 ** 21 - Page_Size;
      Budget_Required : constant := 6;
      Backing, Reserved, First, Second : U64;
      Caller : Process.Process_Record;
      Space : Memory.Virtual.Address_Space renames Caller.Space;
      Writable : constant Memory.Virtual.Permissions := (True, True, False, True, False);
      Read_Only : constant Memory.Virtual.Permissions := (True, False, False, True, False);
      Rights : Memory.Virtual.Permissions;
      Data : Bytes (0 .. 7);
      Pattern : constant Bytes := (11, 22, 33, 44, 55, 66, 77, 88);
      S : Status;
      procedure Check_Revoked_Read is
         Request : Owner_Call;
         Entry_State : IO.Handle_Entry renames Caller.Handles.Entries (1);
         Address : constant U64 := Base + Page_Size - 4;
         Offset : constant U64 := 17;
         procedure Queue_Read is
         begin
            if not Memory.Virtual.Check_User (Space, Address, Pattern'Length, True) then
               HAL.Console.Panic ("read revocation probe destination");
            end if;
            Request.Reply := (Pattern'Length, Success);
            Entry_State.IO_Pending := True;
            Request.Handle_Reserved := True;
         end Queue_Read;
         procedure Check_Denied is
         begin
            Copy_Read_Result (Request, Caller);
            if not Entry_State.IO_Pending or else Entry_State.Offset /= Offset then
               HAL.Console.Panic ("read handle changed during copy");
            end if;
            Finish_Read (Request, Caller);
            if Request.Reply.Error /= Permission_Denied or else Request.Reply.Value /= 0 or else
              Entry_State.IO_Pending or else Entry_State.Offset /= Offset or else Raw.Load8 (First + Page_Size - 4) /= 11
            then
               HAL.Console.Panic ("revoked read completion");
            end if;
         end Check_Denied;
      begin
         Caller.Hardware_Root := Kernel_Root;
         Entry_State.Active := True;
         Entry_State.Offset := Offset;
         Request.Handle := IO.Handle (U64 (Entry_State.Generation) * 256 + 1);
         Request.Address := Address;
         Request.Length := Pattern'Length;
         Request.Source (0 .. Pattern'Length - 1) := (others => 0);
         Queue_Read;
         Memory.Spaces.Protect (Arena, Space, Kernel_Root, Base + Page_Size, Page_Size, Read_Only, S);
         if S /= Success then HAL.Console.Panic ("read revocation protect"); end if;
         Check_Denied;
         Memory.Spaces.Protect (Arena, Space, Kernel_Root, Base + Page_Size, Page_Size, Writable, S);
         if S /= Success then HAL.Console.Panic ("read revocation restore"); end if;
         Queue_Read;
         Memory.Spaces.Release (Arena, Space, Kernel_Root, Base + Page_Size, Page_Size, S);
         if S /= Success then HAL.Console.Panic ("read revocation unmap"); end if;
         Check_Denied;
         Memory.Spaces.Release (Arena, Space, Kernel_Root, Base, Page_Size, S);
         if S /= Success then HAL.Console.Panic ("read revocation cleanup"); end if;
         HAL.Console.Line ("AXIOM:VFS:COPY-OUT-REVOKED:PASS");
      end Check_Revoked_Read;
   begin
      Memory.Physical.Allocate (State.Pages, 2 * Budget_Required, Page_Size, Memory.Physical.Kernel, Backing, S);
      if S /= Success then HAL.Console.Panic ("fragmented test backing"); end if;
      for Budget in 1 .. Budget_Required loop
         Memory.Physical.Reset (Arena);
         Memory.Physical.Add_Region (Arena, Backing, U64 (2 * Budget) * Page_Size, S);
         if S /= Success then HAL.Console.Panic ("fragmented test arena"); end if;
         Memory.Physical.Allocate (Arena, 2 * Budget, Page_Size, Memory.Physical.Kernel, Reserved, S);
         if S /= Success or else Reserved /= Backing then HAL.Console.Panic ("fragmented test reserve"); end if;
         for Index in 0 .. Budget - 1 loop
            Raw.Store64 (Backing + U64 (2 * Index) * Page_Size, U64'Last);
            Memory.Physical.Release (Arena, Backing + U64 (2 * Index) * Page_Size, 1, S);
            if S /= Success then HAL.Console.Panic ("fragmented test release"); end if;
         end loop;
         Memory.Spaces.Allocate (Arena, Space, Kernel_Root, Base, 2 * Page_Size, Writable, S);
         if Budget < Budget_Required then
            if S /= Out_Of_Memory then HAL.Console.Panic ("fragmented allocation OOM"); end if;
         else
            if S /= Success then HAL.Console.Panic ("fragmented allocation"); end if;
            HAL.MMU.Query_Page (Kernel_Root, Base, First, Rights, S);
            if S /= Success or else not Rights.Writable or else Raw.Load64 (First) /= 0 then
               HAL.Console.Panic ("fragmented first leaf");
            end if;
            HAL.MMU.Query_Page (Kernel_Root, Base + Page_Size, Second, Rights, S);
            if S /= Success or else not Rights.Writable or else Raw.Load64 (Second) /= 0 or else
              Second = First or else Second = First + Page_Size or else First = Second + Page_Size then
               HAL.Console.Panic ("fragmented second leaf");
            end if;
            User_Copy.Write (Space, Base + Page_Size - 4, Pattern, S);
            if S /= Success or else Raw.Load8 (First + Page_Size - 4) /= 11 or else Raw.Load8 (Second) /= 55 then
               HAL.Console.Panic ("fragmented write");
            end if;
            Memory.Spaces.Protect (Arena, Space, Kernel_Root, Base, 2 * Page_Size, Read_Only, S);
            if S /= Success then HAL.Console.Panic ("fragmented protect"); end if;
            for Index in 0 .. 1 loop
               HAL.MMU.Query_Page (Kernel_Root, Base + U64 (Index) * Page_Size, Reserved, Rights, S);
               if S /= Success or else Rights.Writable or else Reserved /= (if Index = 0 then First else Second) then
                  HAL.Console.Panic ("fragmented protected leaf");
               end if;
            end loop;
            User_Copy.Write (Space, Base + Page_Size - 4, (0 .. 7 => 0), S);
            if S /= Permission_Denied then HAL.Console.Panic ("fragmented write protection"); end if;
            User_Copy.Read (Space, Base + Page_Size - 4, Data, S);
            if S /= Success or else Data /= Pattern then HAL.Console.Panic ("fragmented read"); end if;
            Memory.Spaces.Protect (Arena, Space, Kernel_Root, Base, 2 * Page_Size, Writable, S);
            if S /= Success then HAL.Console.Panic ("fragmented restore"); end if;
            Check_Revoked_Read;
         end if;
         if Arena.Available /= Budget or else Memory.Virtual.Check_User (Space, Base, 1) then
            HAL.Console.Panic ("fragmented reclaim");
         end if;
         for Index in 0 .. 1 loop
            HAL.MMU.Query_Page (Kernel_Root, Base + U64 (Index) * Page_Size, Reserved, Rights, S);
            if S /= Not_Found then HAL.Console.Panic ("fragmented stale leaf"); end if;
         end loop;
         Memory.Spaces.Allocate (Arena, Space, Kernel_Root, Base, 2 * Page_Size, Writable, S, Deferred => True);
         if S /= Success or else Arena.Available /= Budget - 1 then HAL.Console.Panic ("deferred reservation"); end if;
         HAL.MMU.Query_Page (Kernel_Root, Base, Reserved, Rights, S);
         if S /= Not_Found then HAL.Console.Panic ("deferred reservation installed PTE"); end if;
         Memory.Spaces.Protect (Arena, Space, Kernel_Root, Base, 2 * Page_Size, Read_Only, S);
         if S /= Success then HAL.Console.Panic ("deferred protect"); end if;
         Memory.Spaces.Populate (Arena, Space, Kernel_Root, Base, 1, True, S);
         if S /= Permission_Denied or else Arena.Available /= Budget - 1 then HAL.Console.Panic ("deferred write"); end if;
         Memory.Spaces.Populate (Arena, Space, Kernel_Root, Base, 2 * Page_Size, False, S);
         if Budget < Budget_Required then
            if S /= Out_Of_Memory or else Arena.Available /= Budget - 1 or else
              Memory.Virtual.Check_User (Space, Base, 1, Resident => True) then
               HAL.Console.Panic ("deferred range OOM rollback");
            end if;
            HAL.MMU.Query_Page (Kernel_Root, Base, First, Rights, S);
            if S /= Not_Found then HAL.Console.Panic ("deferred range retained a PTE"); end if;
         elsif S /= Success or else not Memory.Virtual.Check_User (Space, Base, 2 * Page_Size, Resident => True) then
            HAL.Console.Panic ("deferred range populate");
         end if;
         Memory.Spaces.Populate (Arena, Space, Kernel_Root, Base, 1, False, S);
         if Budget < Budget_Required - 2 then
            if S /= Out_Of_Memory or else Arena.Available /= Budget - 1 then HAL.Console.Panic ("deferred OOM"); end if;
         else
            if S /= Success then HAL.Console.Panic ("deferred populate"); end if;
            HAL.MMU.Query_Page (Kernel_Root, Base, First, Rights, S);
            if S /= Success or else Rights.Writable or else Raw.Load64 (First) /= 0 then
               HAL.Console.Panic ("deferred leaf");
            end if;
            if Budget < Budget_Required then
               Memory.Spaces.Populate (Arena, Space, Kernel_Root, Base, 2 * Page_Size, False, S);
               if S /= Out_Of_Memory then HAL.Console.Panic ("deferred second leaf OOM"); end if;
               HAL.MMU.Query_Page (Kernel_Root, Base, Second, Rights, S);
               if S /= Success or else First /= Second then HAL.Console.Panic ("rollback lost pre-existing leaf"); end if;
            end if;
         end if;
         Memory.Spaces.Release (Arena, Space, Kernel_Root, Base, 2 * Page_Size, S);
         if S /= Success or else Arena.Available /= Budget then HAL.Console.Panic ("deferred reclaim"); end if;
      end loop;
      Arena.Emergency_Reserve := 1;
      Memory.Spaces.Allocate (Arena, Space, Kernel_Root, Base, 2 * Page_Size, Writable, S);
      if S /= Out_Of_Memory or else Arena.Available /= Budget_Required or else
        Memory.Virtual.Check_User (Space, Base, 1) then HAL.Console.Panic ("emergency reserve eager rollback"); end if;
      Memory.Spaces.Allocate (Arena, Space, Kernel_Root, Base, 2 * Page_Size, Writable, S, Deferred => True);
      if S /= Success then HAL.Console.Panic ("emergency reserve deferred mapping"); end if;
      Memory.Spaces.Populate (Arena, Space, Kernel_Root, Base, 2 * Page_Size, False, S);
      if S /= Out_Of_Memory or else Arena.Available /= Budget_Required - 1 or else
        Memory.Virtual.Check_User (Space, Base, 1, Resident => True) then
         HAL.Console.Panic ("emergency reserve demand rollback");
      end if;
      Memory.Spaces.Release (Arena, Space, Kernel_Root, Base, 2 * Page_Size, S);
      if S /= Success or else Arena.Available /= Budget_Required then HAL.Console.Panic ("emergency reserve reclaim"); end if;
      declare
         Pressure_Base : constant U64 := Base + Page_Size;
         Zero_Page : constant U64 := Pressure_Base + Page_Size;
         Target : constant U64 := Zero_Page + Page_Size;
         Budget : constant := 8;
         Watermark : Natural;
      begin
         Memory.Physical.Reset (Arena);
         Memory.Physical.Add_Region (Arena, Backing, Budget * Page_Size, S);
         if S /= Success then HAL.Console.Panic ("pressure test arena"); end if;
         Memory.Spaces.Allocate (Arena, Space, Kernel_Root, Pressure_Base, 3 * Page_Size, Writable,
                                 S, Deferred => True);
         if S /= Success then HAL.Console.Panic ("pressure test reservation"); end if;
         Memory.Spaces.Populate (Arena, Space, Kernel_Root, Pressure_Base, 2 * Page_Size, True, S);
         if S /= Success or else Arena.Available = 0 then HAL.Console.Panic ("pressure test budget"); end if;
         Watermark := Arena.Available;
         Arena.Emergency_Reserve := Watermark;
         User_Copy.Write (Space, Pressure_Base + Page_Size - 8, Pattern, S);
         if S /= Success then HAL.Console.Panic ("pressure test pattern"); end if;
         Memory.Spaces.Populate_With_Reclaim (Arena, Space, Kernel_Root, Zero_Page, 2 * Page_Size, True, S);
         if S /= Out_Of_Memory or else not Memory.Virtual.Check_User (Space, Zero_Page, 1, Resident => True) then
            HAL.Console.Panic ("pressure reclaim inside requested range");
         end if;
         Memory.Spaces.Populate_With_Reclaim (Arena, Space, Kernel_Root, Target, 1, True, S);
         if S /= Success or else Arena.Available /= Watermark then HAL.Console.Panic ("pressure reclaim retry"); end if;
         HAL.MMU.Query_Page (Kernel_Root, Zero_Page, First, Rights, S);
         if S /= Not_Found or else Memory.Virtual.Check_User (Space, Zero_Page, 1, Resident => True) then
            HAL.Console.Panic ("pressure reclaim stale backing");
         end if;
         User_Copy.Read (Space, Pressure_Base + Page_Size - 8, Data, S);
         if S /= Success or else Data /= Pattern then HAL.Console.Panic ("pressure reclaim lost data"); end if;
         Memory.Spaces.Populate_With_Reclaim (Arena, Space, Kernel_Root, Zero_Page, 1, False, S);
         if S /= Success or else Arena.Available /= Watermark then HAL.Console.Panic ("pressure reclaim refault"); end if;
         User_Copy.Read (Space, Zero_Page, Data, S);
         if S /= Success or else Data /= (Data'Range => 0) then HAL.Console.Panic ("pressure reclaim nonzero refault"); end if;
         Memory.Spaces.Release (Arena, Space, Kernel_Root, Pressure_Base, 3 * Page_Size, S);
         if S /= Success or else Arena.Available /= Budget then HAL.Console.Panic ("pressure release"); end if;
      end;
      Memory.Physical.Release (State.Pages, Backing, 2 * Budget_Required, S);
      if S /= Success then HAL.Console.Panic ("fragmented test backing release"); end if;
      HAL.Console.Line ("AXIOM:MMU:FRAGMENTED:PASS");
      HAL.Console.Line ("AXIOM:MMU:POPULATE-ROLLBACK:PASS");
      HAL.Console.Line ("AXIOM:MMU:EMERGENCY-RESERVE:PASS");
      HAL.Console.Line ("AXIOM:MMU:PRESSURE-RECLAIM:PASS");
   end Check_Fragmented_Mapping;

   procedure Submit_Request (Task_State : not null Thread_Access; CPU : SMP.CPU_Index);
   procedure Service_Memory (CPU : SMP.CPU_Index; Pages : in out Memory.Physical.Allocator);

   type Probe_Allocator is access all Memory.Physical.Allocator;
   Reclaim_Probe_Arena : Probe_Allocator;

   procedure Probe_Memory_Owner (CPU : SMP.CPU_Index; Argument : U64; Result : out Status) is
      pragma Unreferenced (Argument);
   begin
      Service_Memory (CPU, Reclaim_Probe_Arena.all);
      Result := Success;
   end Probe_Memory_Owner;

   procedure Check_Global_Reclaim (Info : Boot.Protocol.Boot_Info;
                                   Arena : aliased in out Memory.Physical.Allocator) is
      Budget : constant := 16;
      Base : constant U64 := Memory.Spaces.User_First;
      Writable : constant Memory.Virtual.Permissions := (True, True, False, True, False);
      Caller : Process.Process_Record renames Processes.Entries (1);
      Victim : Process.Process_Record renames Processes.Entries (2);
      Initial_Victim_Generation : constant U32 := Victim.Generation;
      Backing, Frame : U64;
      Watermark : Natural;
      Rights : Memory.Virtual.Permissions;
      Data : Bytes (1 .. 1);
      Result : Status;
      Task_State : aliased Thread;
      procedure Resolve (Index : Positive; Write : Boolean; Reuse_Victim : Boolean := False) is
         CPU : constant SMP.CPU_Index := This_CPU;
         Victim_PID : constant Process.PID := Process.Table.Identifier (Processes, 2);
         Reply : Thread_Access;
         Job : SMP.Work.Ticket;
         Served : Boolean;
         Reused : Boolean := False;
      begin
         Task_State.Id := Process.Table.Identifier (Processes, Index);
         Task_State.Request.Caller := Task_State.Id;
         Task_State.Request.Operation := Resolve_Miss;
         Task_State.Request.Phase := Preparing;
         Task_State.Request.Address := Base + Page_Size;
         Task_State.Request.Write_Miss := Write;
         Submit_Request (Task_State'Unchecked_Access, CPU);
         while Wire.Inboxes (CPU).Replies.Count = 0 loop
            Served := False;
            for Owner in 0 .. Memory_Domains - 1 loop
               if Wire.Inboxes (Owner).Memory_Requests.Count /= 0 then
                  Served := True;
                  if Reuse_Victim and then not Reused and then Owner = Memory_Owner (Victim_PID) and then
                    (for some Cell of Wire.Transfers => Cell.Phase = Posted and then Cell.Destination = Owner and then
                      Cell.Message.Call.Reclaim.Phase = Reclaim_Victim and then Cell.Message.Call.Reclaim.Victim = Victim_PID)
                  then
                     Victim.Generation := Victim.Generation + 1;
                     Reused := True;
                  end if;
                  if Owner = CPU then
                     Service_Memory (CPU, Arena);
                  else
                     SMP.Work.Submit (Owner, Probe_Memory_Owner'Access, 0, Job, Result);
                     if Result = Success then SMP.Work.Wait (Job, 5_000_000, Result); end if;
                     if Result /= Success then HAL.Console.Panic ("remote reclaim test service"); end if;
                  end if;
               end if;
            end loop;
            if not Served then HAL.Console.Panic ("lost memory owner request"); end if;
         end loop;
         Reply := Take_Reply (CPU);
         if Reply /= Task_State'Unchecked_Access or else Reply.Request.Phase /= Ready or else
           (Reuse_Victim and then not Reused) or else Wire.CPUs (CPU).Outstanding /= 0 or else Wire.Inboxes (CPU).Replies.Count /= 0 or else
           (for some Owner in 0 .. Memory_Domains - 1 => Wire.Inboxes (Owner).Memory_Requests.Count /= 0) then
            HAL.Console.Panic ("memory owner reply delivery");
         end if;
         Result := Reply.Request.Reply.Error;
         Reply.Request.Phase := Vacant;
      end Resolve;
   begin
      Memory.Physical.Allocate (State.Pages, Budget, Page_Size, Memory.Physical.Kernel, Backing, Result);
      if Result /= Success then HAL.Console.Panic ("global reclaim test backing"); end if;
      Memory.Physical.Reset (Arena);
      Memory.Physical.Add_Region (Arena, Backing, Budget * Page_Size, Result);
      if Result /= Success then HAL.Console.Panic ("global reclaim test arena"); end if;
      Reclaim_Probe_Arena := Arena'Unchecked_Access;
      for Index in 1 .. 2 loop
         declare Item : Process.Process_Record renames Processes.Entries (Index);
         begin
            HAL.MMU.Create (State.Pages, Info, Item.Hardware_Root, Result, Identity_Hole => Owner_Backing);
            if Result /= Success then HAL.Console.Panic ("global reclaim test root"); end if;
            Item.State := Process.Blocked;
            Memory.Spaces.Allocate (Arena, Item.Space, Item.Hardware_Root, Base, 2 * Page_Size,
                                    Writable, Result, Deferred => True);
            if Result /= Success then HAL.Console.Panic ("global reclaim test mapping"); end if;
            Memory.Spaces.Populate (Arena, Item.Space, Item.Hardware_Root, Base,
                                    U64 (Index) * Page_Size, True, Result);
            if Result /= Success then HAL.Console.Panic ("global reclaim test populate"); end if;
            User_Copy.Write (Item.Space, Base, (1 => 42), Result);
            if Result /= Success then HAL.Console.Panic ("global reclaim test pattern"); end if;
         end;
      end loop;
      Watermark := Arena.Available;
      Arena.Emergency_Reserve := Watermark;
      Resolve (1, True, Reuse_Victim => True);
      if Result /= Out_Of_Memory or else Arena.Available /= Watermark or else
        Victim.Generation = Initial_Victim_Generation or else
        not Memory.Virtual.Check_User (Victim.Space, Base + Page_Size, 1, Resident => True) then
         HAL.Console.Panic ("reclaim accepted stale victim PID");
      end if;
      Resolve (1, True);
      if Result /= Success or else Arena.Available /= Watermark then HAL.Console.Panic ("global reclaim retry"); end if;
      HAL.MMU.Query_Page (Victim.Hardware_Root, Base + Page_Size, Frame, Rights, Result);
      if Result /= Not_Found or else Memory.Virtual.Check_User (Victim.Space, Base + Page_Size, 1, Resident => True) then
         HAL.Console.Panic ("global reclaim stale victim mapping");
      end if;
      User_Copy.Read (Victim.Space, Base, Data, Result);
      if Result /= Success or else Data (1) /= 42 then HAL.Console.Panic ("global reclaim lost victim data"); end if;
      Resolve (2, False);
      if Result /= Success then HAL.Console.Panic ("global reclaim victim refault"); end if;
      User_Copy.Read (Victim.Space, Base + Page_Size, Data, Result);
      if Result /= Success or else Data (1) /= 0 then HAL.Console.Panic ("global reclaim refault was not zero"); end if;
      User_Copy.Write (Victim.Space, Base + Page_Size, (1 => 43), Result);
      if Result /= Success then HAL.Console.Panic ("global reclaim dirty pattern"); end if;
      Resolve (1, True);
      if Result /= Out_Of_Memory or else Arena.Available /= Watermark or else
        Memory.Virtual.Check_User (Caller.Space, Base + Page_Size, 1, Resident => True) then
         HAL.Console.Panic ("memory owner out-of-memory reply");
      end if;
      for Index in 1 .. 2 loop
         declare Item : Process.Process_Record renames Processes.Entries (Index);
         begin
            Memory.Spaces.Release (Arena, Item.Space, Item.Hardware_Root, Base, 2 * Page_Size, Result);
            if Result /= Success then HAL.Console.Panic ("global reclaim test mapping release"); end if;
            HAL.MMU.Destroy (State.Pages, Item.Hardware_Root);
         end;
      end loop;
      Process.Table.Initialize (Processes);
      Reclaim_Probe_Arena := null;
      if Arena.Available /= Budget then HAL.Console.Panic ("global reclaim leaked frames"); end if;
      Memory.Physical.Release (State.Pages, Backing, Budget, Result);
      if Result /= Success then HAL.Console.Panic ("global reclaim test backing release"); end if;
      HAL.Console.Line ("AXIOM:MMU:GLOBAL-ZERO-RECLAIM:PASS");
      if Memory_Domains > 1 then HAL.Console.Line ("AXIOM:MMU:REMOTE-RECLAIM:PASS"); end if;
   end Check_Global_Reclaim;

   procedure Check_Leaf_Rollback (Info : Boot.Protocol.Boot_Info) is
      Arena : aliased Memory.Physical.Allocator;
      Backing, PA : U64;
      Rights : Memory.Virtual.Permissions;
      S : Status;
      Base : constant U64 := 2 ** 40;
      Table_Pages : constant := 3;
   begin
      Memory.Physical.Allocate (State.Pages, 4, Page_Size, Memory.Physical.Kernel, Backing, S);
      if S /= Success then HAL.Console.Panic ("leaf test backing"); end if;
      for Budget in 0 .. Table_Pages loop
         Memory.Physical.Reset (Arena);
         if Budget > 0 then
            Memory.Physical.Add_Region (Arena, Backing, U64 (Budget) * Page_Size, S);
            if S /= Success then HAL.Console.Panic ("leaf test arena"); end if;
         end if;
         HAL.MMU.Map_Page (Arena, Kernel_Root, Base, Backing + 3 * Page_Size,
           (True, True, False, True, False), S);
         if (Budget < Table_Pages and then S /= Out_Of_Memory) or else
           (Budget = Table_Pages and then S /= Success) then
            HAL.Console.Put ("leaf budget="); HAL.Console.Hex (U64 (Budget));
            HAL.Console.Put (" status="); HAL.Console.Hex (U64 (Status'Pos (S)));
            HAL.Console.Put (" available="); HAL.Console.Hex (U64 (Arena.Available));
            HAL.Console.Line ("");
            HAL.Console.Panic ("leaf allocation budget");
         end if;
         HAL.MMU.Query_Page (Kernel_Root, Base, PA, Rights, S);
         if (Budget < Table_Pages and then S /= Not_Found) or else
           (Budget = Table_Pages and then
              (S /= Success or else PA /= Backing + 3 * Page_Size or else not Rights.User)) then
            HAL.Console.Panic ("leaf query");
         end if;
         HAL.MMU.Unmap_Page (Arena, Kernel_Root, Base, S);
         HAL.MMU.Activate (Kernel_Root);
         if Arena.Available /= Budget then HAL.Console.Panic ("leaf rollback pages"); end if;
         HAL.MMU.Query_Page (Kernel_Root, Base, PA, Rights, S);
         if S /= Not_Found then HAL.Console.Panic ("leaf unmap"); end if;
      end loop;
      Memory.Physical.Release (State.Pages, Backing, 4, S);
      if S /= Success then HAL.Console.Panic ("leaf test release"); end if;
      HAL.Console.Line ("AXIOM:MMU:LEAF:PASS");
      Check_Fragmented_Mapping (Arena);
      Check_Global_Reclaim (Info, Arena);
   end Check_Leaf_Rollback;

   procedure Destroy_Space (Slot : Positive; Id : Process.PID) is
      Root : constant U64 := Processes.Entries (Slot).Hardware_Root;
      S : Status;
   begin
      if Partitioned and then This_CPU /= Memory_Owner (Id) then
         HAL.Console.Panic ("address space destruction outside its owner");
      end if;
      if Root = 0 or else not Quiesce (Slot, Root) then
         HAL.Console.Panic ("retired user root is active");
      end if;
      declare
         Pages : Memory.Physical.Allocator renames Pages_For (Root).all;
      begin
         HAL.MMU.Destroy (Pages, Root);
         for Mapping of Processes.Entries (Slot).Space.Entries loop
            if Mapping.Active then
               Memory.Spaces.Release_Backing (Pages, Mapping, S);
               if S /= Success then HAL.Console.Panic ("process mapping reclaim"); end if;
            end if;
         end loop;
      end;
      Resume_Root (Slot);
   end Destroy_Space;

   procedure Release_Process_Memory (Id : Process.PID) is
      Slot : constant Natural := Process.Table.Resolve (Processes, Id);
   begin
      if Slot = 0 or else Processes.Entries (Slot).State /= Process.Zombie then
         HAL.Console.Panic ("attempt to reclaim live process");
      end if;
      Destroy_Space (Slot, Id);
      Processes.Entries (Slot).Hardware_Root := 0;
   end Release_Process_Memory;

   procedure Close_Handles (Slot : Positive) is
      Table : IO.Handle_Table renames Processes.Entries (Slot).Handles;
   begin
      if This_CPU /= IO_Owner then HAL.Console.Panic ("handle retirement outside VFS owner"); end if;
      IO.Handles.Close_All (Table, State.Files);
      if (for some Item of Table.Entries => Item.Active) then HAL.Console.Panic ("process still owns handles"); end if;
   end Close_Handles;

   procedure Reap (Id : Process.PID; Code : out U32) is
      Slot : constant Natural := Process.Table.Resolve (Processes, Id);
      S : Status;
   begin
      Release_Process_Memory (Id);
      Process.Table.Wait (Processes, Processes.Entries (Slot).Parent, Id, Code, S);
      if S /= Success then HAL.Console.Panic ("process reap"); end if;
   end Reap;

   procedure Finish_Job (Slot : Positive; Id : Process.PID; Code : U32; Failed : Boolean := False) is
      Job : Jobs.Job_Id renames Process_Jobs (Slot);
      Result : Status;
      Collected : U32;
   begin
      if Job = Jobs.No_Job then return; end if;
      if This_CPU /= Memory_Owner (Id) then HAL.Console.Panic ("job completion outside owner"); end if;
      if Failed then Jobs.Fail (Job_Owners (This_CPU), Job, Result);
      else Jobs.Complete (Job_Owners (This_CPU), Job, Code, Result); end if;
      if Result /= Success then HAL.Console.Panic ("job completion"); end if;
      Jobs.Wait (Job_Owners (This_CPU), Job, Collected, Result);
      if Result /= Success or else Collected /= Code then HAL.Console.Panic ("job collection"); end if;
      Job := Jobs.No_Job;
      if not Failed then Job_Completed := True; end if;
   end Finish_Job;

   procedure Abort_Process (Id : Process.PID) is
      Slot : constant Natural := Process.Table.Resolve (Processes, Id);
      S : Status;
      Code : U32;
   begin
      if Slot = 0 then return; end if;
      if Processes.Entries (Slot).State /= Process.Zombie then
         Process.Table.Exit_Process (Processes, Id, State.Files, 127, S);
         if S /= Success then HAL.Console.Panic ("process cancellation"); end if;
      end if;
      if Processes.Entries (Slot).Hardware_Root /= 0 then Release_Process_Memory (Id); end if;
      Process.Table.Wait (Processes, Processes.Entries (Slot).Parent, Id, Code, S);
      if S /= Success then HAL.Console.Panic ("process cancellation reap"); end if;
   end Abort_Process;

   procedure Reparent_Children (Parent : Process.PID) is
   begin
      for Slot in Processes.Entries'Range loop
         if Processes.Entries (Slot).State /= Process.Unused and then Processes.Entries (Slot).Parent = Parent then
            if Processes.Entries (Slot).State = Process.Zombie and then
              Processes.Entries (Slot).Hardware_Root = 0 then
               Abort_Process (Process.PID (U64 (Processes.Entries (Slot).Generation) * 256 + U64 (Slot)));
            else
               Processes.Entries (Slot).Parent := Process.Kernel_PID;
            end if;
         end if;
      end loop;
   end Reparent_Children;

   procedure Notify_Orphans (Parent : Process.PID) is
      Family : Process_Endpoint renames Local_Endpoint (Parent).all;
   begin
      for Child of Family.Children loop
         if Child /= Process.Kernel_PID then
            declare Owner : constant SMP.CPU_Index := Memory_Owner (Child);
            begin
               Orphan_Queues.Post (Wire.Inboxes (Owner).Orphans, (Parent, Child));
               Kick (Owner);
            end;
         end if;
      end loop;
      Family.Children := (others => Process.Kernel_PID);
   end Notify_Orphans;

   procedure Service_Orphans (CPU : SMP.CPU_Index) is
      Code : U32;
      Result : Status;
      Notice : Orphan_Notice;
      Found : Boolean;
   begin
      Wire.CPUs (CPU).Orphan_Active := True;
      loop
         Orphan_Queues.Take (Wire.Inboxes (CPU).Orphans, Notice, Found);
         exit when not Found;
         declare
            Family : Process_Endpoint renames Local_Endpoint (Notice.Child).all;
            Slot : constant PID_Slot := Process.Table.Slot_Of (Notice.Child);
         begin
            if Family.Id = Notice.Child and then Family.Parent = Notice.Parent then
               if Family.Waiter /= No_Request then HAL.Console.Panic ("orphan has a live waiter"); end if;
               Family.Parent := Process.Kernel_PID;
               Locks.Acquire (Guard);
               if Process.Table.Resolve (Processes, Notice.Child) /= Slot then HAL.Console.Panic ("orphan PID"); end if;
               Processes.Entries (Slot).Parent := Process.Kernel_PID;
               if Family.Phase = Exited then
                  Process.Table.Wait (Processes, Process.Kernel_PID, Notice.Child, Code, Result);
                  if Result /= Success then HAL.Console.Panic ("orphan zombie reap"); end if;
                  Family := (others => <>);
               end if;
               Locks.Release (Guard);
               Owner_Orphan := True;
            end if;
         end;
      end loop;
      Wire.CPUs (CPU).Orphan_Active := False;
      Kick (State.CPUs.Bootstrap);
   end Service_Orphans;

   procedure Publish_Reply (Message : in out Owner_Message);
   procedure Retire_Group_Member (Id : Process.PID; Member : Thread_Id; Code : U32);
   procedure Post_Memory (Message : Owner_Message; Destination : Runtime_CPU);
   procedure Wait_Reply (Token : Request_Token; Code : U32);

   procedure Finish_Resident_Exit (Message : Owner_Message; Slot : Positive) is
      Id : constant Process.PID := Message.Call.Caller;
      Source_CPU : constant Runtime_CPU := Message.Token.Source;
      Family : Process_Endpoint renames Local_Endpoint (Id).all;
      Parent : constant Process.PID := Family.Parent;
      Code : U32 := Processes.Entries (Slot).Exit_Code;
   begin
      if Family.Id /= Id or else Family.Phase /= Draining then HAL.Console.Panic ("invalid process exit endpoint"); end if;
      Notify_Orphans (Id);
      Family.Phase := Exited;
      Family.Inbox := (others => <>);
      if Parent = Process.Kernel_PID then
         declare Result : Status;
         begin
            Process.Table.Wait (Processes, Parent, Id, Code, Result);
            if Result /= Success then HAL.Console.Panic ("resident process reap"); end if;
            Family := (others => <>);
         end;
      elsif Family.Waiter /= No_Request then
         declare
            Waiter : constant Request_Token := Family.Waiter;
         begin
            Family.Waiter := No_Request;
            Family.Phase := Collecting;
            Owner_Wait_Parked := True;
            Wait_Reply (Waiter, Code);
         end;
      end if;
      if Parent = Resident_Entry and then Code = 73 and then Resident_Entry_CPU /= Source_CPU then
         Resident_Remote_Completed := True;
      end if;
      if Id = Resident_Entry then Resident_Exit := Code; end if;
      if ((Balance_Probe = Idle_Target and then Message.Argument in 2 ** 31 + 1 .. 2 ** 31 + 2) or else
          (Balance_Probe = Busy_Target and then Message.Argument in 2 ** 31 + 4 .. 2 ** 31 + 9)) and then
        Code = U32 (Message.Argument) then
         Balance_Probe_Exits := Balance_Probe_Exits + 1;
         if Balance_Probe = Idle_Target and then Source_CPU /= State.CPUs.Bootstrap then Balance_Probe_Moved := True; end if;
      end if;
      Residents := Residents - 1;
      Kick (State.CPUs.Bootstrap);
   end Finish_Resident_Exit;

   procedure Retire (Message : in out Owner_Message; Slot : Positive; Stack_Only : Boolean) is
      Request : Owner_Call renames Message.Call;
      Item : Process.Process_Record renames Processes.Entries (Slot);
      Root : constant U64 := Item.Hardware_Root;
      Result : Status;
   begin
      if Stack_Only then
         declare
            Group : Group_Owner renames Local_Endpoint (Request.Caller).Group;
         begin
            if Message.Thread_Number = 0 or else Group.Live = 0 or else
              Group.Members (Message.Thread_Number).Phase /= Active_Member or else
              Group.Members (Message.Thread_Number).Generation /= Message.Thread_Generation then
               HAL.Console.Panic ("invalid retired thread");
            end if;
            Locks.Release (Guard);
            if Root = 0 or else not Quiesce (Slot, Root) then HAL.Console.Panic ("retired stack root is active"); end if;
            Memory.Spaces.Release_Stack (Pages_For (Root).all, Item.Space, Root,
                                         Message.Stack - Stack_Size, Stack_Size, Result);
            Resume_Root (Slot);
            Locks.Acquire (Guard);
            if Result /= Success then HAL.Console.Panic ("retired stack release"); end if;
            if Message.Token.Source /= This_CPU then Remote_Stack_Reclaimed := True; end if;
            Group.Live := Group.Live - 1;
            Retire_Group_Member (Request.Caller, Message.Thread_Number, Request.Exit_Code);
            if Group.Live /= 0 then
               Publish_Reply (Message);
               return;
            end if;
         end;
         Request.Exit_Code := Local_Endpoint (Request.Caller).Group.Members (1).Code;
      end if;
      Item.State := Process.Retiring;
      declare Family : Process_Endpoint renames Local_Endpoint (Request.Caller).all;
      begin
         if Family.Id /= Request.Caller or else Family.Phase /= Live then HAL.Console.Panic ("invalid retiring endpoint"); end if;
         Family.Phase := Draining;
      end;
      Locks.Release (Guard);
      Destroy_Space (Slot, Request.Caller);
      Locks.Acquire (Guard);
      Item.Hardware_Root := 0;
      Finish_Job (Slot, Request.Caller, Request.Exit_Code);
      if Message.Token.Source /= This_CPU then Remote_Process_Reclaimed := True; end if;
      Request.Operation := Close_Process;
      Request.Phase := Queued;
      Post_IO (Message);
   end Retire;

   procedure Read_Image (Path : String; Image : out Bytes; Length : out Natural;
                         Result : out Status; Transport : Storage.Device) is
      use type Storage.Read_Operation, VFS.Node_Kind;
      Node : VFS.Node_Id;
   begin
      Length := 0;
      if Transport.Read /= null then
         VFS.Mounts.Lookup (State.Files, Path, Node, Result, Block.Read'Access, Transport.Read);
      else
         VFS.Mounts.Lookup (State.Files, Path, Node, Result);
      end if;
      if Result /= Success then return; end if;
      if State.Files.Nodes (Node).Kind /= VFS.Regular then Result := Invalid_Argument; return; end if;
      VFS.Mounts.Read (State.Files, Node, 0, Image, Length, Result, Transport);
      if Result = Success and then (Length = 0 or else Length /= State.Files.Nodes (Node).Length) then
         Result := Unsupported;
      end if;
   end Read_Image;

   procedure Reserve_Process (Parent : Process.PID; Id : out Process.PID; Result : out Status;
                              Home : CPU_Request := No_CPU) is
      Identity : Process.Credentials;
      Parent_Slot : Natural;
   begin
      Id := Process.Kernel_PID;
      if Parent /= Process.Kernel_PID then
         Parent_Slot := Process.Table.Resolve (Processes, Parent);
         if Parent_Slot = 0 then Result := Bad_Handle; return; end if;
         Identity := Processes.Entries (Parent_Slot).Identity;
      end if;
      if Home = No_CPU then
         Process.Table.Create (Processes, Parent, Identity, Id, Result);
      else
         if Home /= This_CPU then HAL.Console.Panic ("remote process slot reservation"); end if;
         Process.Table.Create (Processes, Parent, Identity, Id, Result,
                               First_Slot => Home + 1, Slot_Stride => Memory_Domains);
      end if;
   end Reserve_Process;

   procedure Validate_Image (Image : Bytes; Plan : out Boot.ELF.Layout; Result : out Status) is
   begin
      Boot.ELF.Validate (Image, Architecture.ELF_Machine, Plan, Result, Expected_Type => 2);
      if Result /= Success then return; end if;
      if Plan.Dynamic_Size /= 0 then Result := Unsupported; return; end if;
      for Index in 1 .. Plan.Count loop
         if not Aligned (Plan.Segments (Index).Virtual_Base, Page_Size) or else
           Plan.Segments (Index).Virtual_Base < 16#400000# or else
           Plan.Segments (Index).Virtual_Base + Plan.Segments (Index).Memory_Size >= 16#800000# then
            Result := Corrupt; return;
         end if;
      end loop;
   end Validate_Image;

   procedure Install_Image (Info : Boot.Protocol.Boot_Info; Slot : Positive; Id : Process.PID; Image : Bytes;
                            Result : out Status; Shared_Threads : Natural := 0;
                            May_Edit_Files : Boolean := False) is
      Plan : Boot.ELF.Layout;
      Root, Physical, Length : U64;
      S : Status;
      Pool : Page_Pool_Access := State.Pages'Access;
      procedure Install (VA, PA, Size : U64; Rights : Memory.Virtual.Permissions) is
      begin
         Memory.Virtual.Map (Processes.Entries (Slot).Space, VA, PA, Size, Rights, Result);
         if Result /= Success then
            -- Ownership transfers to Space only after its mapping succeeds.
            Memory.Physical.Release (Pool.all, PA, Positive (Size / Page_Size), S);
            return;
         end if;
         for I in 0 .. Natural (Size / Page_Size) - 1 loop
            HAL.MMU.Map_Page (Pool.all, Root, VA + U64 (I) * Page_Size,
                              PA + U64 (I) * Page_Size, Rights, Result);
            if Result /= Success then return; end if;
         end loop;
      end Install;
   begin
      if Partitioned then
         if This_CPU /= Memory_Owner (Id) then HAL.Console.Panic ("process image outside its owner"); end if;
         Pool := Page_Pools (This_CPU)'Access;
      end if;
      Validate_Image (Image, Plan, Result);
      if Result /= Success then return; end if;
      HAL.MMU.Create (Pool.all, Info, Root, Result, Identity_Hole => Owner_Backing);
      if Result /= Success then return; end if;
      Processes.Entries (Slot).Hardware_Root := Root;
      Protect_Kernel (Pool.all, Root, Result);
      if Result /= Success then return; end if;
      Processes.Entries (Slot).May_Edit_Files := May_Edit_Files;
      for I in 1 .. Plan.Count loop
         declare Seg : Boot.ELF.Segment renames Plan.Segments (I);
         begin
            Length := ((Seg.Memory_Size + Page_Size - 1) / Page_Size) * Page_Size;
            Memory.Physical.Allocate (Pool.all, Positive (Length / Page_Size),
                                      Page_Size, Memory.Physical.Process, Physical, Result);
            if Result /= Success then return; end if;
            Raw.Zero (Physical, Length);
            Raw.Copy (Physical, Raw.Number (Image'Address) + Seg.Offset, Seg.File_Size);
            HAL.CPU.Sync_Code (Physical, Length);
            Install (Seg.Virtual_Base, Physical, Length,
                     (True, (Seg.Flags and 2) /= 0, (Seg.Flags and 1) /= 0, True, False));
            if Result /= Success then return; end if;
         end;
      end loop;
      for Index in 0 .. Natural'Max (1, Shared_Threads) - 1 loop
         Memory.Physical.Allocate (Pool.all, Thread_Probe.Stack_Pages, Page_Size,
                                   Memory.Physical.Process, Physical, Result);
         if Result /= Success then return; end if;
         Raw.Zero (Physical, Stack_Size);
         Install (Stack_Top (Index) - Stack_Size, Physical, Stack_Size, (True, True, False, True, False));
         if Result /= Success then return; end if;
      end loop;
      if Shared_Threads > 0 then
         Memory.Physical.Allocate (Pool.all, 1, Page_Size, Memory.Physical.Process, Physical, Result);
         if Result /= Success then return; end if;
         Raw.Zero (Physical, Page_Size);
         Raw.Store64 (Physical, U64 (Shared_Threads));
         Install (Thread_Probe.Results_Page, Physical, Page_Size, (True, True, False, True, False));
         if Result /= Success then return; end if;
      end if;
      if Partitioned then Locks.Acquire (Guard); end if;
      Process.Table.Make_Ready (Processes, Id, Plan.Entry_Point, Stack_Top (0), Result);
      if Partitioned then Locks.Release (Guard); end if;
   end Install_Image;

   procedure Open_Console (Id : Process.PID; Result : out Status) is
      Slot : constant Natural := Process.Table.Slot_Of (Id);
      Handle : IO.Handle;
   begin
      IO.Handles.Open (Processes.Entries (Slot).Handles, State.Files, "/dev/console",
                       (False, True), Handle, Result);
   end Open_Console;

   procedure Load (Info : Boot.Protocol.Boot_Info; Path : String;
                   Id : out Process.PID; Result : out Status; Shared_Threads : Natural := 0;
                   May_Edit_Files : Boolean := False; Parent : Process.PID := Process.Kernel_PID;
                   Transport : Storage.Device := (others => <>)) is
      Image : Bytes (0 .. VFS.Max_File_Size - 1);
      Length : Natural;
   begin
      Id := Process.Kernel_PID;
      Read_Image (Path, Image, Length, Result, Transport);
      if Result /= Success then return; end if;
      Reserve_Process (Parent, Id, Result);
      if Result /= Success then return; end if;
      Open_Console (Id, Result);
      if Result = Success then
         Install_Image (Info, Process.Table.Slot_Of (Id), Id, Image (0 .. Length - 1), Result, Shared_Threads, May_Edit_Files);
      end if;
      if Result /= Success then
         Abort_Process (Id);
         Id := Process.Kernel_PID;
      end if;
   end Load;

   Ready_CPUs : aliased U32 with Atomic;

   procedure Enqueue_Child (Plan : in out Run_Plan; Child : Process.PID;
                            Argument : U64; Result : out Status; Resident : Boolean;
                            On_CPU : CPU_Request := No_CPU);

   function Pick_Thread (CPU : SMP.CPU_Index; Entity : Fair.Entity_Id) return Thread_Access is
      Plan : Run_Plan renames Local_Plan.all;
   begin
      if Private_Online then
         for Task_State of Local_Private.Threads loop
            if Task_State.Id /= Process.Kernel_PID and then Task_State.Entity = Entity then return Task_State'Access; end if;
         end loop;
         return null;
      end if;
      if not Plan.Shared then
         for Task_State of Plan.Threads loop
            if Task_State.Entity = Entity then return Task_State'Access; end if;
         end loop;
         for Task_State of Children loop
            if Task_State.CPU = CPU and then Task_State.Entity = Entity then return Task_State'Access; end if;
         end loop;
      end if;
      for Group of Groups loop
         if Group.Live /= 0 then
            for Id in 1 .. Group.Limit loop
               declare Context : constant Thread_Access := Group.Threads (Id).Context;
               begin
                  if Context /= null and then Context.CPU = CPU and then Context.Entity = Entity then
                     return Context;
                  end if;
               end;
            end loop;
         end if;
      end loop;
      return null;
   end Pick_Thread;

   procedure Initialize_CPU (CPU : SMP.CPU_Index; Argument : U64; Result : out Status) is
      pragma Unreferenced (Argument);
      Bootstrap : constant Boolean := CPU = State.CPUs.Bootstrap;
      Mode : U64;
   begin
      HAL.Context.Initialize (Boot_CPUs (CPU).Trap_Stack, U64 (CPU), Boot_CPUs (CPU).Local, Result);
      if Result /= Success then return; end if;
      Mode := HAL.Context.Enable_Extended (Boolean'Pos (Bootstrap));
      if Mode = 0 or else (not Bootstrap and then Mode /= Extended_Mode) then Result := Unsupported; return; end if;
      if Bootstrap then Extended_Mode := Mode; end if;
      HAL.MMU.Activate (Kernel_Root);
      HAL.Timer.Initialize (Saved_Info, Result, CPU = State.CPUs.Bootstrap);
      if Result /= Success then return; end if;
      if State.CPUs.Count > 1 then
         HAL.Interrupts.Initialize_Shootdown (U64 (CPU), State.CPUs.CPUs (CPU).Hardware_Id, Result);
      end if;
      if Result = Success then Fibers.Enable_CPU (CPU); end if;
   end Initialize_CPU;

   procedure Post_Memory (Message : Owner_Message; Destination : Runtime_CPU) is
   begin
      Send (Wire.Inboxes (Destination).Memory_Requests, Destination, Message);
   end Post_Memory;

   procedure Queue_Boot_Image (Argument : U64; Destination : CPU_Request; Id : out Process.PID;
                               Result : out Status) is
   begin
      Reserve_Process (Process.Kernel_PID, Id, Result);
      if Result /= Success then return; end if;
      declare
         Message : Owner_Message;
         Request : Owner_Call renames Message.Call;
      begin
         Message.Token := New_Request;
         Request.Caller := Id;
         Request.Operation := Open_Boot_Console;
         Request.Address := Argument;
         Request.Destination := Destination;
         Request.Phase := Queued;
         Boot_Count := Boot_Count + 1;
         Boot_Batch (Boot_Count) := (Id, Argument, Destination);
         Boot_Loads := Boot_Loads + 1;
         Post_IO (Message);
      end;
   end Queue_Boot_Image;

   procedure Post_Retirement (Task_State : not null Thread_Access; Operation : Request_Operation; Code : U32) is
      Message : Owner_Message;
      Request : Owner_Call renames Message.Call;
   begin
      if Task_State.Request.Phase /= Vacant then HAL.Console.Panic ("retirement with pending request"); end if;
      Message.Token := New_Request;
      Message.Thread_Number := Task_State.Owner;
      Message.Thread_Generation := Task_State.Generation;
      if Operation = Retire_Stack then Message.Stack := Task_State.Stack; end if;
      Message.Argument := Task_State.Argument;
      Request.Caller := Task_State.Id;
      Request.Operation := Operation;
      Request.Exit_Code := Code;
      Request.Phase := Queued;
      Drop_Execution (Task_State.all);
      Post_Memory (Message, Memory_Owner (Request.Caller));
   end Post_Retirement;

   procedure Submit_Request (Task_State : not null Thread_Access; CPU : SMP.CPU_Index) is
      Message : Owner_Message;
   begin
      if Task_State.Request.Phase /= Preparing or else CPU /= This_CPU then
         HAL.Console.Panic ("invalid owner request");
      end if;
      Task_State.Request.Phase := Queued;
      Message.Token := New_Request (Task_State);
      Message.Call := Task_State.Request;
      Message.Thread_Number := Task_State.Owner;
      Message.Thread_Generation := Task_State.Generation;
      if Message.Call.Operation in Resolve_Miss | User_Call then
         Message.Call.Reclaim := (others => <>);
         Post_Memory (Message, Memory_Owner (Message.Call.Caller));
      else
         Post_IO (Message);
      end if;
   end Submit_Request;

   procedure Publish_Reply (Message : in out Owner_Message) is
      Destination : constant Runtime_CPU := Message.Token.Source;
   begin
      if Message.Call.Phase /= In_Flight then HAL.Console.Panic ("invalid owner reply"); end if;
      Message.Call.Phase := Ready;
      Send (Wire.Inboxes (Destination).Replies, Destination, Message, Reply => True);
   end Publish_Reply;

   procedure Reply_Group (Id : Process.PID; Waiter : Group_Waiter; Number : U64; Value : U64) is
      Token : Request_Token renames Waiter.Token;
      Cell : Transfer_Cell renames Wire.Transfers (Token.Source, Token.Slot);
      Message : Owner_Message;
   begin
      if Token = No_Request or else Cell.Phase /= Held or else Cell.Destination /= This_CPU or else
        Cell.Message.Token /= Token or else Cell.Message.Thread_Number /= Waiter.Number or else
        Cell.Message.Call.Operation /= User_Call or else Cell.Message.Call.Number /= Number or else
        Cell.Message.Call.Caller /= Id then
         HAL.Console.Panic ("invalid thread-group wake token");
      end if;
      Message := Cell.Message;
      Message.Call.Reply := (Value, Success);
      Message.Call.Phase := In_Flight;
      Publish_Reply (Message);
   end Reply_Group;

   procedure Grant_Owned_Mutex (Id : Process.PID; Mutex : in out Owned_Mutex) is
      Waiter : constant Group_Waiter := Mutex.Waiting (1);
   begin
      if Mutex.Count = 0 then Mutex.Holder := 0; return; end if;
      Mutex.Count := Mutex.Count - 1;
      for Index in 1 .. Mutex.Count loop Mutex.Waiting (Index) := Mutex.Waiting (Index + 1); end loop;
      Mutex.Waiting (Mutex.Count + 1) := (others => <>);
      Mutex.Holder := Waiter.Number;
      Reply_Group (Id, Waiter, 17, 0);
   end Grant_Owned_Mutex;

   procedure Retire_Group_Member (Id : Process.PID; Member : Thread_Id; Code : U32) is
      Group : Group_Owner renames Local_Endpoint (Id).Group;
      State : Group_Member renames Group.Members (Member);
      Waiter : constant Group_Waiter := State.Waiter;
   begin
      if State.Phase /= Active_Member or else State.Joining /= 0 then HAL.Console.Panic ("invalid group retirement"); end if;
      for Mutex of Group.Mutexes loop
         if Mutex.Holder = Member then Grant_Owned_Mutex (Id, Mutex); end if;
      end loop;
      State.Code := Code;
      State.Phase := Retired_Member;
      if Waiter.Token /= No_Request then
         Group.Members (Waiter.Number).Joining := 0;
         State.Waiter := (others => <>);
         State.Phase := Reaped_Member;
         Reply_Group (Id, Waiter, 20, U64 (Code));
      end if;
   end Retire_Group_Member;

   procedure Service_Group_Call (Message : in out Owner_Message) is
      Request : Owner_Call renames Message.Call;
      Endpoint : Process_Endpoint renames Local_Endpoint (Request.Caller).all;
      Group : Group_Owner renames Endpoint.Group;
      Member : constant Thread_Id := Message.Thread_Number;
      Peer : Thread_Id;
      Handle : constant U64 := Request.Arg0;
   begin
      if Endpoint.Id /= Request.Caller or else Endpoint.Phase /= Live or else not Request.Shared or else
        Member = 0 or else Group.Members (Member).Phase /= Active_Member or else
        Group.Members (Member).Generation /= Message.Thread_Generation then
         HAL.Console.Panic ("invalid group syscall caller");
      end if;
      Request.Reply := (0, Invalid_Argument);
      if Request.Number = 20 then
         if Handle mod 256 in 1 .. U64 (Serving_CPUs * 2) then
            Peer := Thread_Id (Handle mod 256);
            declare
               Target : Group_Member renames Group.Members (Peer);
            begin
               if Target.Phase in New_Member | Reaped_Member or else U64 (Target.Generation) /= Handle / 256 then
                  Request.Reply.Error := Not_Found;
               elsif Target.Waiter.Token /= No_Request then
                  Request.Reply.Error := Busy;
               else
                  while Peer /= 0 and then Peer /= Member loop Peer := Group.Members (Peer).Joining; end loop;
                  if Peer = 0 then
                     if Target.Phase = Retired_Member then
                        Target.Phase := Reaped_Member;
                        Request.Reply := (U64 (Target.Code), Success);
                     else
                        Group.Members (Member).Joining := Thread_Id (Handle mod 256);
                        Target.Waiter := (Member, Message.Token);
                        Owner_Join_Parked := True;
                        return;
                     end if;
                  end if;
               end if;
            end;
         end if;
      elsif Handle in 1 .. U64 (Mutex_Id'Last) then
         declare Mutex : Owned_Mutex renames Group.Mutexes (Mutex_Id (Handle));
         begin
            if Request.Number = 18 then
               if Mutex.Holder /= Member then Request.Reply.Error := Permission_Denied;
               else
                  Grant_Owned_Mutex (Request.Caller, Mutex);
                  Request.Reply.Error := Success;
               end if;
            elsif Mutex.Holder = 0 then
               Mutex.Holder := Member;
               Request.Reply.Error := Success;
            elsif Mutex.Holder /= Member then
               if Mutex.Count = Mutex.Waiting'Length then Request.Reply.Error := No_Space;
               else
                  Mutex.Count := Mutex.Count + 1;
                  Mutex.Waiting (Mutex.Count) := (Member, Message.Token);
                  Owner_Mutex_Parked := True;
                  return;
               end if;
            end if;
         end;
      end if;
      Publish_Reply (Message);
   end Service_Group_Call;

   procedure Forget_Collected (Message : in out Owner_Message) is
   begin
      Message.Call.Operation := Forget_Child;
      Post_Memory (Message, Memory_Owner (Message.Call.Caller));
   end Forget_Collected;

   procedure Wait_Reply (Token : Request_Token; Code : U32) is
      Cell : Transfer_Cell renames Wire.Transfers (Token.Source, Token.Slot);
      Message : Owner_Message;
   begin
      if Cell.Phase /= Held or else Cell.Destination /= This_CPU or else Cell.Message.Token /= Token or else
        Cell.Message.Call.Operation /= Wait_Exit then HAL.Console.Panic ("invalid wait claim"); end if;
      Message := Cell.Message;
      Message.Call.Reply := (U64 (Code), Success);
      Message.Call.Phase := In_Flight;
      Forget_Collected (Message);
   end Wait_Reply;

   procedure Wait_For_Exit (Message : in out Owner_Message; CPU : SMP.CPU_Index) is
      Request : Owner_Call renames Message.Call;
      Child : Process_Endpoint renames Local_Endpoint (Request.Peer).all;
   begin
      Request.Reply := (0, Bad_Handle);
      if Child.Id /= Request.Peer or else Child.Phase = Inactive then
         Publish_Reply (Message);
         return;
      end if;
      Request.Reply.Error := Permission_Denied;
      if Child.Parent /= Request.Caller then Publish_Reply (Message); return; end if;
      if CPU /= Memory_Owner (Request.Caller) then Remote_Owner_Wait := True; end if;
      if Child.Phase = Exited then
         Child.Phase := Collecting;
         Owner_Wait_Ready := True;
         Forget_Collected (Message);
      elsif Child.Phase = Collecting or else Child.Waiter /= No_Request then
         Request.Reply.Error := Busy;
         Publish_Reply (Message);
      else
         Child.Waiter := Message.Token;
      end if;
   end Wait_For_Exit;

   procedure Offer_Job (Message : in out Owner_Message) is
      Request : Owner_Call renames Message.Call;
      Peers : Placement.Directory (0 .. Serving_CPUs - 1);
   begin
      for CPU in Peers'Range loop
         declare Local : CPU_Summary renames Wire.CPUs (CPU);
         begin
            Peers (CPU) := (True, Local.Assigned + Wire.Inboxes (CPU).Admissions.Count + Wire.Inboxes (CPU).Memory_Requests.Count,
                           Local.Free_Page_Summary,
                           SMP.Topology.Distance_Rank (State.CPUs, Message.Token.Source, CPU));
         end;
      end loop;
      Request.Destination := Placement.Choose (Peers, Request.Tried);
      if Request.Destination = No_CPU then
         Request.Operation := Load_Process;
         Publish_Reply (Message);
         return;
      end if;
      Request.Tried (Request.Destination) := True;
      Request.Operation := Reserve_Job;
      Request.Phase := Queued;
      Post_Memory (Message, Request.Destination);
   end Offer_Job;

   procedure Admit_Job (CPU : Runtime_CPU; Slot : Positive; Request : in out Owner_Call;
                        Image : Bytes; Pages : Memory.Physical.Allocator) is
      Manager : Jobs.Manager renames Job_Owners (CPU);
      Layout : Boot.ELF.Layout;
      Estimate : U64 := U64 (Kernel_Root_Pages + Thread_Probe.Stack_Pages);
      Program : String (1 .. Jobs.Max_Program);
      Program_Length : Natural;
      Reserved : U64;
      Submitted : Jobs.Job_Id;
      Cleanup : Status;
   begin
      Validate_Image (Image, Layout, Request.Reply.Error);
      if Request.Reply.Error /= Success then
         Job_Rejected := True;
         return;
      end if;
      for Index in 1 .. Layout.Count loop
         Estimate := Estimate + (Layout.Segments (Index).Memory_Size + Page_Size - 1) / Page_Size;
      end loop;
      if Estimate > U64 (Pages.Available) then Request.Reply.Error := Out_Of_Memory; return; end if;
      Jobs.Submit (Manager, Request.Path (1 .. Request.Path_Length), 0, Jobs.Interactive,
                   Processes.Entries (Slot).Identity.User_Id, Estimate, 0, Submitted, Request.Reply.Error);
      if Request.Reply.Error /= Success then return; end if;
      Jobs.Admit (Manager, Program, Program_Length, Reserved, Process_Jobs (Slot), Request.Reply.Error);
      if Request.Reply.Error /= Success then
         Jobs.Cancel (Manager, Submitted, Cleanup);
         if Cleanup /= Success then HAL.Console.Panic ("job admission rollback"); end if;
      elsif Process_Jobs (Slot) /= Submitted or else Reserved /= Estimate or else
        Program (1 .. Program_Length) /= Request.Path (1 .. Request.Path_Length) then
         HAL.Console.Panic ("unexpected local job admission");
      end if;
   end Admit_Job;

   procedure Service_Memory (CPU : SMP.CPU_Index; Pages : in out Memory.Physical.Allocator) is
      Message : Owner_Message;
      Found : Boolean;
      Slot : Natural;
      Destination : CPU_Request := No_CPU;
   begin
      Receive (Wire.Inboxes (CPU).Memory_Requests, Message, Found);
      if not Found then return; end if;
      declare Request : Owner_Call renames Message.Call;
         Progress : Reclaim_Progress renames Request.Reclaim;
         Caller_CPU : constant SMP.CPU_Index := Memory_Owner (Request.Caller);
         Device_Pending : Boolean := False;
      begin
         if (case Request.Operation is
              when Reserve_Job => Request.Phase /= Queued or else CPU /= Request.Destination or else
                 not Request.Owned or else Request.Child /= Process.Kernel_PID,
              when Install_Process => Request.Phase /= In_Flight or else CPU /= Memory_Owner (Request.Child),
              when Finalize_Abort => Request.Phase /= Queued or else CPU /= Memory_Owner (Request.Child),
              when User_Call | Retire_Stack | Retire_Process | Install_Boot_Image | Finalize_Process =>
                 Request.Phase /= Queued or else CPU /= Caller_CPU,
              when Wait_Exit => Request.Phase /= In_Flight or else CPU /= Memory_Owner (Request.Peer),
              when Deliver_Message => Request.Phase /= In_Flight or else CPU /= Memory_Owner (Request.Peer),
              when Copy_Read => Request.Phase /= In_Flight or else CPU /= Caller_CPU,
              when Register_Child | Forget_Child => Request.Phase /= In_Flight or else CPU /= Caller_CPU,
              when Admit_Process => Request.Phase /= In_Flight or else CPU /= Memory_Owner (Request.Child),
              when Collect_Child => Request.Phase /= In_Flight or else CPU /= Memory_Owner (Request.Peer),
              when Resolve_Miss =>
                (if Progress.Phase = Resolve_Fault then Request.Phase /= Queued else Request.Phase /= In_Flight),
              when others => True) then
            HAL.Console.Panic ("invalid memory owner request");
         end if;
         Request.Phase := In_Flight;
         case Request.Operation is
            when Wait_Exit => Wait_For_Exit (Message, CPU); return;
            when Deliver_Message => Deliver (Request, CPU); Publish_Reply (Message); return;
            when User_Call =>
               if Request.Owned and then Request.Number in 17 | 18 | 20 then
                  Service_Group_Call (Message);
                  return;
               end if;
               if Request.Owned and then Request.Number in 6 | 9 | 10 then
                  declare Endpoint : Process_Endpoint renames Local_Endpoint (Request.Caller).all;
                  begin
                     if Endpoint.Id /= Request.Caller or else Endpoint.Phase /= Live then
                        HAL.Console.Panic ("family syscall caller not live");
                     end if;
                     if Request.Number = 6 then
                        Request.Peer := Process.PID (Request.Arg0);
                        if Process.Table.Slot_Of (Request.Peer) in Children'Range then
                           Request.Operation := Wait_Exit;
                           Post_Memory (Message, Memory_Owner (Request.Peer));
                        else
                           Request.Reply := (0, Bad_Handle);
                           Publish_Reply (Message);
                        end if;
                        return;
                     end if;
                     Perform_User_Call (Request, Process.Table.Slot_Of (Request.Caller), Message.Token.Source);
                  end;
                  if Request.Operation = Deliver_Message then Post_Memory (Message, Memory_Owner (Request.Peer));
                  else Publish_Reply (Message); end if;
                  return;
               end if;
            when Register_Child | Forget_Child =>
               declare
                  Parent : Process_Endpoint renames Local_Endpoint (Request.Caller).all;
                  Child : constant Process.PID := (if Request.Operation = Register_Child then Request.Child else Request.Peer);
                  Registered : Process.PID renames Parent.Children (Process.Table.Slot_Of (Child));
               begin
                  if Parent.Id /= Request.Caller or else Parent.Phase /= Live then
                     HAL.Console.Panic ("invalid parent endpoint");
                  end if;
                  if Request.Operation = Register_Child then
                     if Registered /= Process.Kernel_PID then
                        HAL.Console.Panic ("duplicate child registration");
                     end if;
                     Registered := Child;
                     Request.Operation := Admit_Process;
                     Post_Memory (Message, Memory_Owner (Child));
                  else
                     if Registered /= Child then HAL.Console.Panic ("unregistered child collection"); end if;
                     Registered := Process.Kernel_PID;
                     Request.Operation := Collect_Child;
                     Post_Memory (Message, Memory_Owner (Child));
                  end if;
               end;
               return;
            when others => null;
         end case;
         Locks.Acquire (Guard);
         if Request.Operation = Collect_Child then
            declare
               Child : Process_Endpoint renames Local_Endpoint (Request.Peer).all;
               Code : U32;
            begin
               if Child.Id /= Request.Peer or else Child.Parent /= Request.Caller or else Child.Phase /= Collecting then
                  HAL.Console.Panic ("invalid child collection");
               end if;
               Process.Table.Wait (Processes, Child.Parent, Child.Id, Code, Request.Reply.Error);
               if Request.Reply.Error /= Success then HAL.Console.Panic ("uncollectable exit endpoint"); end if;
               Child := (others => <>);
               Request.Reply.Value := U64 (Code);
               Request.Operation := Wait_Exit;
            end;
            Locks.Release (Guard);
            Publish_Reply (Message);
            return;
         end if;
         if Request.Operation = Admit_Process then
            Slot := Process.Table.Resolve (Processes, Request.Child);
            declare
               Child : Process_Endpoint renames Local_Endpoint (Request.Child).all;
               Result : Status;
            begin
               if Slot = 0 or else Child.Phase /= Inactive then HAL.Console.Panic ("invalid child admission"); end if;
               Child := (Id => Request.Child, Parent => Request.Caller, Phase => Live, others => <>);
               Enqueue_Child (Local_Plan.all, Request.Child, Request.Address, Result,
                              Resident => True, On_CPU => Least_Loaded (Message.Token.Source));
               if Result /= Success then HAL.Console.Panic ("job execution admission"); end if;
               if CPU /= State.CPUs.Bootstrap then Remote_Image_Installed := True; end if;
            end;
            Request.Reply.Value := U64 (Request.Child);
            Request.Operation := Load_Process;
            Publish_Reply (Message);
            Locks.Release (Guard);
            return;
         end if;
         if Request.Operation = Reserve_Job then
            Reserve_Process (Request.Caller, Request.Child, Request.Reply.Error, Home => CPU);
            Locks.Release (Guard);
            if Request.Reply.Error = No_Space then
               Offer_Job (Message);
            elsif Request.Reply.Error /= Success then
               Request.Operation := Load_Process;
               Publish_Reply (Message);
            else
               Request.Operation := Load_Process;
               Request.Phase := Queued;
               Post_IO (Message);
            end if;
            return;
         end if;
         if Request.Operation = Install_Boot_Image then
            Slot := Process.Table.Resolve (Processes, Request.Caller);
            if Slot = 0 or else Processes.Entries (Slot).State /= Process.Created then
               HAL.Console.Panic ("invalid boot image reservation");
            end if;
            Locks.Release (Guard);
            Install_Image (Saved_Info, Slot, Request.Caller, Boot_Image (0 .. Boot_Image_Length - 1), Request.Reply.Error);
            if Request.Reply.Error /= Success then HAL.Console.Panic ("boot process installation"); end if;
            declare Family : Process_Endpoint renames Local_Endpoint (Request.Caller).all;
            begin
               if Family.Phase /= Inactive then HAL.Console.Panic ("invalid boot PID endpoint"); end if;
               Family := (Id => Request.Caller, Phase => Live, others => <>);
            end;
            Locks.Acquire (Guard);
            Boot_Loads := Boot_Loads - 1;
            if Boot_Loads = 0 then
               for Index in 1 .. Boot_Count loop
                  declare
                     Boot_Request : Boot_Admission renames Boot_Batch (Index);
                     Result : Status;
                  begin
                     Enqueue_Child (Local_Plan.all, Boot_Request.Id, Boot_Request.Argument, Result,
                                    Resident => True, On_CPU => Boot_Request.Destination);
                     if Result /= Success then HAL.Console.Panic ("boot process admission"); end if;
                  end;
               end loop;
               Boot_Count := 0;
            end if;
            Publish_Reply (Message);
            Locks.Release (Guard);
            return;
         end if;
         if Request.Operation = Install_Process then
            Slot := Process.Table.Resolve (Processes, Request.Child);
            if Slot = 0 or else Processes.Entries (Slot).State /= Process.Created then
               HAL.Console.Panic ("invalid process image reservation");
            end if;
            Locks.Release (Guard);
            Request.Retry_Job := False;
            if Request.Reply.Error = Success then
               declare Image : Staged_Image renames Images (Slot);
               begin
                  Admit_Job (CPU, Slot, Request, Image.Data (0 .. Image.Length - 1), Pages);
                  if Request.Reply.Error = Success then
                     Install_Image (Saved_Info, Slot, Request.Child, Image.Data (0 .. Image.Length - 1), Request.Reply.Error);
                  end if;
                  Request.Retry_Job := Request.Reply.Error in Out_Of_Memory | No_Space;
               end;
            end if;
            Locks.Acquire (Guard);
            if Request.Reply.Error = Success then
               declare Result : Status;
               begin
                  Jobs.Bind (Job_Owners (CPU), Process_Jobs (Slot), Request.Child, Result);
                  if Result /= Success then HAL.Console.Panic ("job binding"); end if;
               end;
               Request.Operation := Register_Child;
               Locks.Release (Guard);
               Post_Memory (Message, Caller_CPU);
            else
               Processes.Entries (Slot).State := Process.Retiring;
               Locks.Release (Guard);
               if Processes.Entries (Slot).Hardware_Root /= 0 then
                  Destroy_Space (Slot, Request.Child);
               end if;
               Locks.Acquire (Guard);
               Processes.Entries (Slot).Hardware_Root := 0;
               Finish_Job (Slot, Request.Child, 127, Failed => True);
               Request.Exit_Code := 127;
               Request.Operation := Abort_Install;
               Request.Phase := Queued;
               Locks.Release (Guard);
               Post_IO (Message);
            end if;
            return;
         end if;
         if Request.Operation in Finalize_Process | Finalize_Abort then
            declare
               Id : constant Process.PID := (if Request.Operation = Finalize_Abort then Request.Child else Request.Caller);
               Result : Status;
               Code : U32;
            begin
               Slot := Process.Table.Resolve (Processes, Id);
               if Slot = 0 or else Processes.Entries (Slot).State /= Process.Retiring or else
                 Processes.Entries (Slot).Hardware_Root /= 0 then
                  HAL.Console.Panic ("invalid process finalization");
               end if;
               Process.Table.Publish_Exit (Processes, Id, Request.Exit_Code, Result);
               if Result /= Success then HAL.Console.Panic ("process exit publication"); end if;
               if Request.Operation = Finalize_Process then
                  Finish_Resident_Exit (Message, Slot);
                  Publish_Reply (Message);
                  Locks.Release (Guard);
               else
                  Process.Table.Wait (Processes, Processes.Entries (Slot).Parent, Id, Code, Result);
                  if Result /= Success then HAL.Console.Panic ("failed image reap"); end if;
                  Request.Child := Process.Kernel_PID;
                  Request.Operation := Load_Process;
                  Locks.Release (Guard);
                  if Request.Retry_Job then Offer_Job (Message);
                  else Publish_Reply (Message); end if;
               end if;
            end;
            return;
         end if;
         if Request.Operation in Retire_Stack | Retire_Process then
            Slot := Process.Table.Resolve (Processes, Request.Caller);
            if Slot = 0 then HAL.Console.Panic ("stale retirement PID"); end if;
            Retire (Message, Slot, Request.Operation = Retire_Stack);
            Locks.Release (Guard);
            return;
         end if;
         if Request.Operation in User_Call | Copy_Read then
            Slot := Process.Table.Resolve (Processes, Request.Caller);
            if Slot = 0 or else Processes.Entries (Slot).State not in Process.Running | Process.Blocked or else
              Processes.Entries (Slot).Hardware_Root = 0 then
               Request.Reply := (0, Not_Found);
            elsif Request.Operation = Copy_Read then
               Copy_Read_Result (Request, Processes.Entries (Slot));
               if Request.Reply.Error = Success and then Request.Reply.Value > 0 and then CPU /= Message.Token.Source then
                  Remote_Copy_Out := True;
               end if;
            else
               if Request.Number in 7 | 8 | 13 then Locks.Release (Guard); end if;
               Perform_User_Call (Request, Slot, Message.Token.Source);
               if Request.Number in 7 | 8 | 13 then Locks.Acquire (Guard); end if;
               Device_Pending := Request.Phase = Preparing;
               if Request.Operation = Deliver_Message then Destination := Memory_Owner (Request.Peer); end if;
               if Request.Reply.Error = Success and then CPU /= Message.Token.Source then
                  case Request.Number is
                     when 7 => Remote_Map := True;
                     when 8 => Remote_Unmap := True;
                     when 13 => Remote_Protect := True;
                     when 19 => Remote_Thread_Stack := True;
                     when others => null;
                  end case;
               end if;
            end if;
         elsif Progress.Phase = Reclaim_Victim then
            if CPU /= Memory_Owner (Progress.Victim) then HAL.Console.Panic ("wrong reclaim owner"); end if;
            Slot := Process.Table.Resolve (Processes, Progress.Victim);
            Progress.Reclaimed := 0;
            Progress.Error := Success;
            if Slot /= 0 then
               declare Victim : Process.Process_Record renames Processes.Entries (Slot);
               begin
                  if Victim.State in Process.Ready | Process.Running | Process.Blocked and then
                    Victim.Hardware_Root /= 0 then
                     if Quiesce (Slot, Victim.Hardware_Root) then
                        Memory.Spaces.Reclaim_Zero_Pages (Pages, Victim.Space, Victim.Hardware_Root,
                          Progress.Budget, Progress.Remaining, Progress.Reclaimed, Progress.Error);
                        Resume_Root (Slot);
                     else
                        Progress.Error := Timed_Out;
                     end if;
                  end if;
               end;
            end if;
            Progress.Phase := Reclaim_Result;
            Destination := Caller_CPU;
         else
            if CPU /= Caller_CPU then HAL.Console.Panic ("wrong fault owner"); end if;
            Slot := Process.Table.Resolve (Processes, Request.Caller);
            if Slot = 0 or else Processes.Entries (Slot).State not in Process.Running | Process.Blocked then
               Request.Reply := (0, Not_Found);
            elsif Progress.Error /= Success then
               Request.Reply := (0, Progress.Error);
            elsif Progress.Phase = Resolve_Fault or else Progress.Reclaimed /= 0 then
               Progress.Remaining := Progress.Remaining - Progress.Reclaimed;
               Populate_Buffer (Pages, Processes.Entries (Slot), Request.Address, 1, Request.Write_Miss,
                                Request.Reply.Error, Reclaim_Peers => False);
               Request.Reply.Value := 0;
            end if;
            while Request.Reply.Error = Out_Of_Memory and then Progress.Attempts < Process.Max_Processes and then
              Progress.Remaining /= 0 and then Progress.Budget /= 0 loop
               declare
                  Candidate : constant Positive := (Slot + Progress.Attempts) mod Process.Max_Processes + 1;
                  Victim : Process.Process_Record renames Processes.Entries (Candidate);
               begin
                  Progress.Attempts := Progress.Attempts + 1;
                  if Candidate /= Slot and then
                    (not Partitioned or else (Candidate - 1) mod Memory_Domains = Caller_CPU) and then
                    Victim.State in Process.Ready | Process.Running | Process.Blocked and then
                    Victim.Hardware_Root /= 0 and then
                    (for some Index in 1 .. Victim.Space.Count => Victim.Space.Entries (Index).Deferred) then
                     Progress.Victim := Process.Table.Identifier (Processes, Candidate);
                     Progress.Phase := Reclaim_Victim;
                     Destination := Memory_Owner (Progress.Victim);
                     exit;
                  end if;
               end;
            end loop;
         end if;
         Locks.Release (Guard);
         if Request.Operation = Copy_Read then
            Request.Operation := Commit_Read;
            Device_Pending := True;
         end if;
         if Device_Pending then
            if Request.Operation = Load_Process then
               Offer_Job (Message);
               return;
            end if;
            Request.Phase := Queued;
            Post_IO (Message);
            return;
         end if;
      end;
      if Destination = No_CPU then Publish_Reply (Message);
      else Post_Memory (Message, Destination); end if;
   end Service_Memory;

   procedure Service_IO is
      Starting : constant Boolean := IO_Message.Token = No_Request;
      Request : Owner_Call renames IO_Message.Call;
      Found : Boolean;
      Slot : Natural;
      procedure Finish is
      begin
         IO_Message.Token := No_Request;
         IO_Busy := False;
         Kick (State.CPUs.Bootstrap);
      end Finish;
   begin
      if This_CPU /= IO_Owner then HAL.Console.Panic ("VFS request outside owner"); end if;
      if Starting then
         IO_Busy := True;
         Receive (Wire.IO_Inbox, IO_Message, Found);
         if not Found then Finish; return; end if;
         if Request.Phase /= Queued or else Request.Operation not in
           Open_File | Read_Data | Write_Data | Edit_Metadata | Load_Process | Handle_Call |
           Commit_Read | Close_Process | Abort_Install | Open_Boot_Console then
            HAL.Console.Panic ("invalid device owner request");
         end if;
         Request.Phase := In_Flight;
         case Request.Operation is
            when Open_Boot_Console =>
               Open_Console (Request.Caller, Request.Reply.Error);
               if Request.Reply.Error /= Success then HAL.Console.Panic ("resident boot console"); end if;
               Request.Operation := Install_Boot_Image;
               Request.Phase := Queued;
               Post_Memory (IO_Message, Memory_Owner (Request.Caller));
               Finish;
               return;
            when Commit_Read | Close_Process | Abort_Install =>
               declare
                  Id : constant Process.PID := (if Request.Operation = Abort_Install then Request.Child else Request.Caller);
               begin
                  Locks.Acquire (Guard);
                  Slot := Process.Table.Resolve (Processes, Id);
                  if Slot = 0 or else (if Request.Operation = Commit_Read then
                     Processes.Entries (Slot).State not in Process.Running | Process.Blocked
                     else Processes.Entries (Slot).State /= Process.Retiring or else
                          Processes.Entries (Slot).Hardware_Root /= 0)
                  then
                     HAL.Console.Panic ("invalid VFS completion state");
                  end if;
                  Locks.Release (Guard);
                  if Request.Operation = Commit_Read then
                     Finish_Read (Request, Processes.Entries (Slot));
                     Request.Operation := Read_Data;
                     Publish_Reply (IO_Message);
                  else
                     Close_Handles (Slot);
                     Request.Operation := (if Request.Operation = Close_Process then Finalize_Process else Finalize_Abort);
                     Request.Phase := Queued;
                     Post_Memory (IO_Message, Memory_Owner (Id));
                  end if;
               end;
               Finish;
               return;
            when others => null;
         end case;
         Worker := (Active => True, others => <>);
      elsif not IO_Ready then
         return;
      end if;
         if Starting then
            if IO_Stack /= 0 then
               Start_IO;
            else
               Run_Call (Request);
               Worker.Active := False;
            end if;
         else
            Continue_IO;
         end if;
         if Worker.Active then return; end if;
         if Request.Operation = Read_Data and then Request.Reply.Error = Success then
            Read_Wakes := Read_Wakes + Worker.Read_Wakes;
            Read_Batches := Read_Batches + Worker.Read_Batches;
         end if;
         Request.IRQ_Completed := (if Request.Operation in Open_File | Read_Data then Worker.Read_Wakes > 0
                                   else Worker.Flush_Wakes > 0);
         if Request.Operation = Load_Process and then Request.Owned and then Request.Child /= Process.Kernel_PID then
            if Request.Reply.Error = Success then Open_Console (Request.Child, Request.Reply.Error); end if;
            Request.Operation := Install_Process;
            Post_Memory (IO_Message, Memory_Owner (Request.Child));
         elsif Request.Operation = Read_Data and then Request.Owned and then Request.Handle_Reserved then
            Request.Operation := Copy_Read;
            Post_Memory (IO_Message, Memory_Owner (Request.Caller));
         else
            Publish_Reply (IO_Message);
         end if;
      Finish;
   end Service_IO;

   procedure Enqueue_Child (Plan : in out Run_Plan; Child : Process.PID;
                            Argument : U64; Result : out Status; Resident : Boolean;
                            On_CPU : CPU_Request := No_CPU) is
      Slot : constant Natural := Process.Table.Resolve (Processes, Child);
      Destination : SMP.CPU_Index := This_CPU;
   begin
      if Slot = 0 then Result := Corrupt; return; end if;
      Result := Success;
      if Resident then
         Process.Table.Start (Processes, Child, Result);
         if Result /= Success then return; end if;
         Destination := (if On_CPU = No_CPU then Least_Loaded (This_CPU) else On_CPU);
         Residents := Residents + 1;
         Post_Admission (Destination, (Id => Child, Root => Processes.Entries (Slot).Hardware_Root, Argument => Argument,
            Entry_Point => Processes.Entries (Slot).Entry_Point, Stack => Processes.Entries (Slot).Stack_Top, others => <>));
         return;
      end if;
      declare
         Task_State : Thread renames Children (Slot);
      begin
         Reset_Context (Task_State, Child, Destination, 0, Argument);
         Groups (Slot).Live := 0;
         Fair.Enqueue (Plan.Queue, Fair.Weight_Unit, 1, Task_State.Entity, Result);
         if Result /= Success then Abort_Process (Child); end if;
      end;
   end Enqueue_Child;

   function Donation_Target (CPU : SMP.CPU_Index; Source_Load : Natural; Try_Busy : Boolean) return CPU_Request is
      Destination : CPU_Request := No_CPU;
      Best_Load : Natural := Source_Load;
   begin
      if Source_Load < 2 then return No_CPU; end if;
      for Peer in 0 .. Serving_CPUs - 1 loop
         if Peer /= CPU then
            declare
               Target : CPU_Summary renames Wire.CPUs (Peer);
               Load : constant Natural := Target.Runnable_Count + Wire.Inboxes (Peer).Admissions.Count;
            begin
               if (if Load = 0 and then Target.Assigned = 0 then True else Try_Busy and then Source_Load >= Load + 2)
                 and then (Load < Best_Load or else (Load = Best_Load and then Destination /= No_CPU and then
                    SMP.Topology.Distance_Rank (State.CPUs, CPU, Peer) <
                    SMP.Topology.Distance_Rank (State.CPUs, CPU, Destination))) then
                  Destination := Peer;
                  Best_Load := Load;
               end if;
            end;
         end if;
      end loop;
      return Destination;
   end Donation_Target;

   procedure Balance_Ready (CPU : SMP.CPU_Index; Yielded : in out Fair.Entity_Id; Result : out Status) is
      Local : CPU_Control renames Local_Control.all;
      Summary : CPU_Summary renames Wire.CPUs (CPU);
      Queue : Fair.Manager renames Local_Plan.Queue;
      Destination : CPU_Request := No_CPU;
      Source_Load : constant Natural := Fair.Count (Queue);
      Target_Load : Natural := Source_Load;
      Now : constant U64 := HAL.Clock.Now;
      function Can_Donate (Task_State : Thread) return Boolean is
        (Task_State.CPU = CPU and then Task_State.Entity /= Fair.No_Entity and then
         Task_State.Saved and then Task_State.Waiting_For = 0 and then
         Task_State.Joining = 0 and then Task_State.Waiting_Child = Process.Kernel_PID and then
         Task_State.Request.Phase = Vacant and then
         (Task_State.Migrated_At = 0 or else Now - Task_State.Migrated_At >= Balance_Interval));
      procedure Donate (Task_State : not null Thread_Access) is
         Credit : constant U64 := U64 (I64'Max (0, Fair.Lag (Queue, Task_State.Entity)));
      begin
         Fair.Remove (Queue, Task_State.Entity, Result);
         if Result /= Success then return; end if;
         if Task_State.Entity = Yielded then Yielded := Fair.No_Entity; end if;
         Task_State.Entity := Fair.No_Entity;
         Summary.Runnable_Count := Source_Load - 1;
         Local.Last_Balance := Now;
         Summary.Assigned := Summary.Assigned - 1;
         if Balance_Probe = Busy_Target and then Target_Load > 0 and then
           Task_State.Argument in 2 ** 31 + 4 .. 2 ** 31 + 6 then Busy_Donation := True; end if;
         Move_Execution (Task_State.all, Destination, Credit);
      end Donate;
   begin
      Result := Success;
      if Serving_CPUs < 2 then return; end if;
      Locks.Acquire (Guard);
      Summary.Runnable_Count := Source_Load;
      if Source_Load < 2 then Locks.Release (Guard); return; end if;
      Destination := Donation_Target (CPU, Source_Load, Now - Local.Last_Balance >= Balance_Interval);
      if Destination /= No_CPU then
         Target_Load := Wire.CPUs (Destination).Runnable_Count + Wire.Inboxes (Destination).Admissions.Count;
         for Task_State of Local_Private.Threads loop
            if Task_State.Id /= Process.Kernel_PID and then Can_Donate (Task_State) then
               Donate (Task_State'Access);
               exit;
            end if;
         end loop;
      end if;
      Locks.Release (Guard);
   end Balance_Ready;

   procedure Check_Fiber_Donation (Argument : U64) is
      Source : constant SMP.CPU_Index := State.CPUs.Bootstrap;
      Started : constant U64 := HAL.Clock.Now;
      Mutex : Fibers.Mutex;
      Result : Status;
   begin
      if Argument = 0 then
         if This_CPU /= Source then HAL.Console.Panic ("fiber probe not started on source"); end if;
         Fibers.Lock (Mutex, Result);
         if Result /= Success then HAL.Console.Panic ("fiber migration probe mutex"); end if;
         Fibers.Yield;
         if This_CPU /= Source then HAL.Console.Panic ("fiber migrated holding mutex"); end if;
         Fibers.Unlock (Mutex, Result);
         if Result /= Success then HAL.Console.Panic ("fiber migration probe mutex release"); end if;
         Fibers.Yield;
         if This_CPU = Source then HAL.Console.Panic ("ready fiber not donated"); end if;
         Fiber_Probe_Moved := True;
      else
         while not Fiber_Probe_Moved loop
            Fibers.Yield;
            if This_CPU /= Source then HAL.Console.Panic ("pinned fiber migrated"); end if;
            if HAL.Clock.Now - Started >= 5_000_000 then HAL.Console.Panic ("fiber donation stalled"); end if;
         end loop;
      end if;
   end Check_Fiber_Donation;

   procedure Resume_Request (Plan : in out Run_Plan; Task_State : in out Thread;
                        Result : out Status; Resident : Boolean) is
      Request : Owner_Call renames Task_State.Request;
   begin
      Result := Corrupt;
      if Request.Phase /= Ready or else Task_State.Id /= Request.Caller then return; end if;
      Result := Success;
      if not Resident and then Task_State.Owner = 0 then Process.Table.Wake (Processes, Task_State.Id, Result); end if;
      if Result = Success then Fair.Enqueue (Plan.Queue, Fair.Weight_Unit, 1, Task_State.Entity, Result); end if;
      if Result /= Success then return; end if;
      if not Resident and then Request.Operation = Load_Process and then Request.Reply.Error = Success then
         Enqueue_Child (Plan, Process.PID (Request.Reply.Value), Request.Address, Request.Reply.Error, Resident);
      end if;
      if Request.Operation = Resolve_Miss then
         if Request.Reply.Error /= Success then
            Task_State.Failed_Miss_Page := Request.Address - Request.Address mod Page_Size;
            Task_State.Failed_Miss_Result := Request.Reply.Error;
         elsif This_CPU = State.CPUs.Bootstrap then
            Resident_Miss_Local := True;
         else
            Resident_Miss_Remote := True;
         end if;
      else
         HAL.Context.Set_User_Return (Raw.Number (Execution_For (Task_State).Frame'Address), Encode (Request.Reply));
      end if;
      Request.Phase := Vacant;
      if Result = Success and then Request.Reply.Error = Unsupported and then Request.Operation = Edit_Metadata and then
        This_CPU /= State.CPUs.Bootstrap then Remote_Edit_Unsupported := True; end if;
      if Result = Success and then Request.Reply.Error = Success then
         if Request.Operation = Open_File and then Request.IRQ_Completed then
            Open_Wakes := Open_Wakes + 1;
         elsif Request.Operation = Read_Data and then Request.IRQ_Completed then
            if This_CPU = State.CPUs.Bootstrap then Local_Read_Resumes := Local_Read_Resumes + 1;
            else Remote_Read_Resumes := Remote_Read_Resumes + 1; end if;
         elsif Request.Operation = Write_Data and then Request.Reply.Value /= 0 and then Request.IRQ_Completed then
            HAL.Console.Line ("AXIOM:VFS:IRQ-WRITE:PASS");
         elsif Request.Operation = Edit_Metadata and then Request.IRQ_Completed then
            HAL.Console.Line ("AXIOM:VFS:IRQ-EDIT:PASS");
            if This_CPU /= State.CPUs.Bootstrap then Remote_Edit_Resumes := Remote_Edit_Resumes + 1; end if;
         end if;
      end if;
   end Resume_Request;

   procedure Cancel_Requests is
      Buffer : Bytes (0 .. Block.Max_Request_Bytes - 1);
      Ignored : Status;
      Discarded : Request_Token;
      Found : Boolean;
      procedure Drain (Box : in out Requests.Inbox) is
      begin
         while Box.Count /= 0 loop Requests.Take (Box, Discarded, Found); end loop;
      end Drain;
      procedure Cancel (Request : in out Owner_Call) is
         Slot, Index : Natural;
      begin
         if Request.Phase = Ready and then Request.Operation = Load_Process and then Request.Reply.Error = Success then
            Abort_Process (Process.PID (Request.Reply.Value));
         end if;
         if Request.Phase in Preparing | Queued | In_Flight and then Request.Handle_Reserved then
            Slot := Process.Table.Resolve (Processes, Request.Caller);
            if Slot /= 0 then
               Index := IO.Handles.Resolve (Processes.Entries (Slot).Handles, Request.Handle);
               if Index /= 0 then Processes.Entries (Slot).Handles.Entries (Index).IO_Pending := False; end if;
            end if;
            Request.Handle_Reserved := False;
         end if;
         Request.Phase := Vacant;
      end Cancel;
   begin
      for Ticket of Worker.Tickets loop
         if Ticket /= Block.Invalid_Ticket then
            loop
               Block.Collect (Ticket, Buffer, Ignored);
               exit when Ignored /= Would_Block;
               HAL.CPU.Pause;
            end loop;
            Ticket := Block.Invalid_Ticket;
         end if;
      end loop;
      if Worker.Active then
         Worker.Abort_Requested := True;
         Continue_IO;
         if Worker.Active then HAL.Console.Panic ("VFS continuation did not cancel"); end if;
      end if;
      if IO_Message.Token /= No_Request then
         Wire.Transfers (IO_Message.Token.Source, IO_Message.Token.Slot).Message := IO_Message;
         IO_Message.Token := No_Request;
      end if;
      Drain (Wire.IO_Inbox);
      for CPU in Runtime_CPU loop
         Drain (Wire.Inboxes (CPU).Memory_Requests);
         Drain (Wire.Inboxes (CPU).Replies);
         for Slot in Request_Slot loop
            declare
               Pending : Continuation renames Boot_CPUs (CPU).Pending (Slot);
               Cell : Transfer_Cell renames Wire.Transfers (CPU, Slot);
            begin
               if Pending.Active then
                  Cancel (Cell.Message.Call);
                  Cell.Phase := Free;
                  if Pending.Task_State /= null then
                     Pending.Task_State.Request.Handle_Reserved := False;
                     Pending.Task_State.Request.Phase := Vacant;
                  end if;
                  Pending.Active := False;
                  Pending.Task_State := null;
               end if;
            end;
         end loop;
         Wire.CPUs (CPU).Outstanding := 0;
         for Task_State of Plans (CPU).Threads loop Cancel (Task_State.Request); end loop;
      end loop;
      for Group of Groups loop
         for Task_State of Group.Workers loop Cancel (Task_State.Request); end loop;
      end loop;
      for Task_State of Children loop Cancel (Task_State.Request); end loop;
   end Cancel_Requests;

   procedure Run_Scheduler (CPU : SMP.CPU_Index; Participants : U64; Result : out Status;
                            Resident : Boolean) is
      Local : CPU_Control renames Local_Control.all;
      Summary : CPU_Summary renames Wire.CPUs (CPU);
      Plan : Run_Plan renames Local_Plan.all;
      Entity : Fair.Entity_Id;
      Value, Root, Entry_Point, Stack, Argument : U64;
      Slot : Natural;
      Code : U32;
      Initial_Count : U32;
      pragma Unreferenced (Initial_Count);
      First, Progress_Since, Last_IO, Current_IO : U64;
      Group_Running, Serving_Requests : Boolean;
      Blocked_Requests : Natural := 0;
      Bootstrap_CPU : constant SMP.CPU_Index := State.CPUs.Bootstrap;
      Bootstrap : constant Boolean := CPU = Bootstrap_CPU;
      Owns_IO : constant Boolean := CPU = IO_Owner;
      Give_Peer_Turn : Boolean := False;
      Announced : Boolean := False;
      Console_Started : Boolean := False;
      Yielded : Fair.Entity_Id := Fair.No_Entity;
      Selected : Thread_Access;
      procedure Start_Balance_Probe (Phase : Balance_Phase) is
         Probe : Process.PID;
         Base : constant U64 := 2 ** 31 + (if Phase = Idle_Target then 0 else 3);
         Count : constant Positive := (if Phase = Idle_Target then 2 else Serving_CPUs + 2);
      begin
         Balance_Probe := Phase;
         Balance_Probe_Exits := 0;
         for Copy in 1 .. Count loop
            Queue_Boot_Image (Base + U64 (Copy),
                              (if Phase = Idle_Target or else Copy <= 3 then Bootstrap_CPU else Copy - 3), Probe, Result);
            exit when Result /= Success;
         end loop;
      end Start_Balance_Probe;
      procedure Wake_Parent (Task_State : in out Thread) is
         Child : constant Process.PID := Task_State.Waiting_Child;
         Exit_Code : U32;
         Wait_Result : Status;
      begin
         if Child = Process.Kernel_PID then return; end if;
         Process.Table.Wait (Processes, Task_State.Id, Child, Exit_Code, Wait_Result);
         if Wait_Result = Would_Block then return; end if;
         Task_State.Waiting_Child := Process.Kernel_PID;
         HAL.Context.Set_User_Return (Raw.Number (Execution_For (Task_State).Frame'Address),
                                      Encode ((U64 (Exit_Code), Wait_Result)));
         if Task_State.Owner = 0 then Process.Table.Wake (Processes, Task_State.Id, Result); end if;
         if Result = Success then Fair.Enqueue (Plan.Queue, Fair.Weight_Unit, 1, Task_State.Entity, Result); end if;
         if Result = Success and then Wait_Result = Success then Plan.Child_Wait_Resumed := True; end if;
      end Wake_Parent;
   begin
      if This_CPU /= CPU then Result := Corrupt; return; end if;
      if Participants > 1 then
         First := HAL.Clock.Now;
         Initial_Count := HAL.CPU.Fetch_Add (Raw.Number (Ready_CPUs'Address), 1);
         while U64 (Ready_CPUs) < Participants loop
            if HAL.Clock.Now - First >= 5_000_000 then Result := Timed_Out; return; end if;
            HAL.CPU.Pause;
         end loop;
         HAL.CPU.Fence;
      end if;
      Result := Success;
      Progress_Since := HAL.Clock.Now;
      Last_IO := IO_Progress;
      while Result = Success loop
         if Resident and then Audit_Private and then not Summary.Private_Audited then Audit_Local_Shard (CPU); end if;
         if not Resident then
            Current_IO := IO_Progress;
            if Current_IO /= Last_IO then
               Last_IO := Current_IO;
               Progress_Since := HAL.Clock.Now;
            elsif HAL.Clock.Now - Progress_Since >= 30_000_000 then
               Locks.Acquire (Guard);
               HAL.Console.Put ("user scheduler stalled: CPU="); HAL.Console.Hex (U64 (CPU));
               HAL.Console.Put (" I/O completions="); HAL.Console.Hex (Last_IO); HAL.Console.Line ("");
               Locks.Release (Guard);
               Result := Timed_Out;
               exit;
            end if;
         end if;
         if Resident then
            Fibers.Admit_Ready (CPU, Plan.Queue, Result);
            exit when Result /= Success;
         end if;
         if Wire.Inboxes (CPU).Admissions.Count /= 0 then
            while Wire.Inboxes (CPU).Admissions.Count /= 0 loop
               declare
                  Item : Admission;
                  Found : Boolean;
               begin
                  Admission_Queues.Take (Wire.Inboxes (CPU).Admissions, Item, Found);
                  if not Found then exit; end if;
                  Slot := Process.Table.Slot_Of (Item.Id);
                  if not Resident or else Slot not in PID_Slot or else Item.Root = 0 then
                     Result := Corrupt;
                  else
                     Selected := Local_Private.Threads (Slot, Thread_Id'Max (1, Item.Number))'Access;
                     if Selected.Id /= Process.Kernel_PID then
                        Result := Corrupt;
                     else
                        Reset_Context (Selected.all, Item.Id, CPU, Item.Number, Item.Argument);
                        Selected.Generation := Item.Generation;
                        Selected.Root := Item.Root;
                        Selected.Entry_Point := Item.Entry_Point;
                        Selected.Stack := Item.Stack;
                        Selected.Migrated_At := Item.Migrated_At;
                        Selected.Interrupted := Item.Interrupted;
                        Selected.Retried_Fault_Page := Item.Retried_Fault_Page;
                        Selected.Retried_Fault_Access := Item.Retried_Fault_Access;
                        Selected.Failed_Miss_Page := Item.Failed_Miss_Page;
                        Selected.Failed_Miss_Result := Item.Failed_Miss_Result;
                        if Item.Migrating then
                           Selected.Execution := Item.Registers;
                           Selected.Saved := True;
                        end if;
                        Fair.Enqueue (Plan.Queue, Fair.Weight_Unit, 1, Selected.Entity, Result, Credit => Item.Credit);
                        if Result = Success then Summary.Assigned := Summary.Assigned + 1; end if;
                     end if;
                  end if;
                  Summary.Runnable_Count := Fair.Count (Plan.Queue);
               end;
               exit when Result /= Success;
            end loop;
            exit when Result /= Success;
         end if;
         if Resident and then Wire.Inboxes (CPU).Orphans.Count /= 0 then Service_Orphans (CPU); end if;
         if Wire.Inboxes (CPU).Memory_Requests.Count /= 0 then
            if Resident then
               Service_Memory (CPU, Page_Pools (CPU));
               Summary.Free_Page_Summary := Page_Pools (CPU).Available;
            else Service_Memory (CPU, State.Pages); end if;
         end if;
         if Owns_IO and then not Give_Peer_Turn and then (IO_Message.Token /= No_Request or else Wire.IO_Inbox.Count /= 0) and then
           not (Plan.Check_Read and then not IO_Overlap and then Blocked_Requests = 1 and then Fair.Count (Plan.Queue) /= 0)
         then
            HAL.Interrupts.Block_Wait_Window;
            Service_IO;
         end if;
         if Owns_IO and then Console_Enabled and then not IO_Busy and then Wire.IO_Inbox.Count = 0 then
            if not Console_Started then
               Storage_Console.Start;
               Console_Started := True;
            end if;
            Storage_Console.Poll;
         end if;
         while Wire.Inboxes (CPU).Replies.Count /= 0 loop
            Selected := Take_Reply (CPU);
            if Selected = null then Kick (Bootstrap_CPU); goto Next_Reply; end if;
            if Blocked_Requests = 0 then Result := Corrupt; exit; end if;
            Blocked_Requests := Blocked_Requests - 1;
            Locks.Acquire (Guard);
            Resume_Request (Plan, Selected.all, Result, Resident);
            Locks.Release (Guard);
            exit when Result /= Success;
            <<Next_Reply>>
         end loop;
         Serving_Requests := Wire.Inboxes (CPU).Memory_Requests.Count /= 0 or else Wire.Inboxes (CPU).Orphans.Count /= 0 or else
           (Owns_IO and then (IO_Message.Token /= No_Request or else Wire.IO_Inbox.Count /= 0));
         exit when Result /= Success;
         Give_Peer_Turn := False;
         if not Resident and then not Plan.Shared then
            Locks.Acquire (Guard);
            for Task_State of Plan.Threads loop
               Wake_Parent (Task_State);
               exit when Result /= Success;
            end loop;
            if Result = Success then
               for Task_State of Children loop
                  if Task_State.CPU = CPU and then Task_State.Owner = 0 then Wake_Parent (Task_State); end if;
                  exit when Result /= Success;
               end loop;
            end if;
            Locks.Release (Guard);
            exit when Result /= Success;
         end if;
         if Plan.Shared then
            Locks.Acquire (Guard);
            for Group of Groups loop
               if Group.Live /= 0 then
                  for Id in 1 .. Group.Limit loop
                     declare
                        Control : Thread_Control renames Group.Threads (Id);
                     begin
                        if Control.State in Pending | Runnable and then Control.Context.CPU = CPU then
                           declare
                              Task_State : Thread renames Control.Context.all;
                              Lock_Granted : constant Boolean := Task_State.Waiting_For /= 0 and then
                                Group.Mutexes (Task_State.Waiting_For).Owner = Id;
                              Join_Ready : constant Boolean := Task_State.Joining /= 0 and then
                                Group.Threads (Task_State.Joining).State = Finished;
                           begin
                              if Control.State = Pending or else Lock_Granted or else Join_Ready then
                                 Fair.Enqueue (Plan.Queue, Fair.Weight_Unit, 1, Task_State.Entity, Result);
                                 exit when Result /= Success;
                                 Control.State := Runnable;
                                 Task_State.Waiting_For := 0;
                                 if Join_Ready then
                                    HAL.Context.Set_User_Return (Raw.Number (Execution_For (Task_State).Frame'Address),
                                      U64 (Group.Threads (Task_State.Joining).Code));
                                    Group.Threads (Task_State.Joining).State := Collected;
                                    Control.Join_Target := 0;
                                    Task_State.Joining := 0;
                                 end if;
                              end if;
                           end;
                        end if;
                     end;
                  end loop;
               end if;
               exit when Result /= Success;
            end loop;
            Group_Running := Plan.Shared and then Groups (Plan.Probe_Group).Live /= 0;
            Locks.Release (Guard);
            exit when Result /= Success;
            if Fair.Count (Plan.Queue) = 0 and then Group_Running and then Blocked_Requests = 0 and then not Serving_Requests then
               Idle_Until_Interrupt;
               goto Next_Round;
            end if;
         end if;
         if Resident then
            Balance_Ready (CPU, Yielded, Result);
            exit when Result /= Success;
         end if;
         if Fair.Count (Plan.Queue) = 0 and then (Blocked_Requests /= 0 or else Serving_Requests) then
            if Wire.Inboxes (CPU).Admissions.Count = 0 and then Wire.Inboxes (CPU).Replies.Count = 0 and then Wire.Inboxes (CPU).Memory_Requests.Count = 0 and then
              Wire.Inboxes (CPU).Orphans.Count = 0 and then
              (not Owns_IO or else (if IO_Message.Token = No_Request then Wire.IO_Inbox.Count = 0 else not IO_Ready)) then
               Idle_Until_Interrupt;
            end if;
            goto Next_Round;
         end if;
         if Fair.Count (Plan.Queue) = 0 then
            exit when not Resident;
            if Bootstrap and then not Announced then
               Locks.Acquire (Guard);
               if Boot_Loads /= 0 or else Residents /= 0 or else IO_Busy or else Wire.IO_Inbox.Count /= 0 or else not Fibers.Drained or else
                 (for some Peer in 0 .. Serving_CPUs - 1 => Wire.CPUs (Peer).Orphan_Active or else
                    Wire.Inboxes (Peer).Orphans.Count /= 0 or else Wire.CPUs (Peer).Outstanding /= 0) then
                  Locks.Release (Guard);
                  if Wire.Inboxes (CPU).Admissions.Count = 0 and then Wire.Inboxes (CPU).Memory_Requests.Count = 0 and then Wire.Inboxes (CPU).Orphans.Count = 0 then
                     Idle_Until_Interrupt;
                  end if;
                  goto Next_Round;
               end if;
               if Resident_Exit /= 0 or else (Serving_CPUs > 1 and then not Resident_Remote_Completed) then
                  HAL.Console.Put ("resident init exit code="); HAL.Console.Hex (U64 (Resident_Exit));
                  HAL.Console.Panic ("resident process lifecycle");
               end if;
               if not (Owner_Wait_Parked and Owner_Wait_Ready and Owner_IPC and Owner_Orphan) or else
                 (Serving_CPUs > 1 and then not (Remote_Owner_Wait and Remote_Owner_IPC)) then
                  HAL.Console.Panic ("resident wait or IPC owner round trip did not drain");
               end if;
               if not Owner_Mutex_Parked or else not Owner_Join_Parked then
                  HAL.Console.Panic ("resident mutex or join did not park at owner");
               end if;
               if not Resident_Fiber_Interleaved or else Available_Kernel_Pages /= Resident_Free_Kernel or else
                 (for some Peer in 0 .. Serving_CPUs - 1 => Page_Pools (Peer).Available /= Resident_Free_Pages (Peer)) then
                  HAL.Console.Panic ("resident mixed scheduling or page reclamation");
               end if;
               for Peer in 0 .. Serving_CPUs - 1 loop
                  if Wire.Inboxes (Peer).Admissions.Count /= 0 or else Wire.Inboxes (Peer).Replies.Count /= 0 or else
                    Wire.Inboxes (Peer).Memory_Requests.Count /= 0 or else Wire.CPUs (Peer).Active_Root /= 0 or else
                    Wire.CPUs (Peer).Assigned /= 0 or else Jobs.Reserved_Pages (Job_Owners (Peer)) /= 0 or else
                    Jobs.Count (Job_Owners (Peer), Jobs.Empty) /= Jobs.Max_Jobs then
                     HAL.Console.Panic ("resident scheduler inbox did not drain");
                  end if;
               end loop;
               declare
                  References : Natural := 0;
               begin
                  for Node of State.Files.Nodes loop References := References + Node.Open_Count; end loop;
                  if References /= Resident_Open_References or else
                    (for some Item of Processes.Entries => Item.State /= Process.Unused or else Item.Hardware_Root /= 0)
                  then
                     HAL.Console.Panic ("resident process or handle leak");
                  end if;
               end;
               if not Job_Completed or else not Job_Rejected or else
                 (for some Job of Process_Jobs => Job /= Jobs.No_Job) then
                  HAL.Console.Panic ("resident job lifecycle did not drain");
               end if;
               if not Resident_Miss_Local or else (Serving_CPUs > 1 and then not Resident_Miss_Remote) then
                  HAL.Console.Panic ("missing memory owner round trip");
               end if;
               if Serving_CPUs > 1 then
                  if not (Remote_Map and Remote_Unmap and Remote_Protect and Remote_Copy_Out and Remote_Thread_Stack) then
                     HAL.Console.Panic ("missing remote syscall owner round trip");
                  end if;
                  case Balance_Probe is
                     when Not_Started =>
                        Start_Balance_Probe (Idle_Target);
                        Locks.Release (Guard);
                        goto Next_Round;
                     when Idle_Target =>
                        if not Balance_Probe_Moved or else Balance_Probe_Exits /= 2 then
                           HAL.Console.Panic ("resident automatic balance probe");
                        end if;
                        HAL.Console.Line ("AXIOM:SCHED:BALANCE:PASS");
                        Start_Balance_Probe (Busy_Target);
                        Locks.Release (Guard);
                        goto Next_Round;
                     when Busy_Target =>
                        if not Busy_Donation or else Balance_Probe_Exits /= Serving_CPUs + 2 then
                           HAL.Console.Panic ("resident nonempty queue balance probe");
                        end if;
                  end case;
                  if not Fiber_Probe_Started then
                     Fiber_Probe_Started := True;
                     Fibers.Submit (Check_Fiber_Donation'Access, 0, CPU, Result, Migratable => True);
                     if Result /= Success then HAL.Console.Panic ("fiber donation probe admission"); end if;
                     Fibers.Submit (Check_Fiber_Donation'Access, 1, CPU, Result);
                     if Result /= Success then HAL.Console.Panic ("pinned fiber probe admission"); end if;
                     Locks.Release (Guard);
                     goto Next_Round;
                  end if;
                  if not Fiber_Probe_Moved then HAL.Console.Panic ("fiber donation probe did not drain"); end if;
                  if not (Remote_Image_Installed and Remote_Stack_Reclaimed and Remote_Process_Reclaimed) then
                     HAL.Console.Panic ("missing remote lifecycle owner round trip");
                  end if;
               end if;
               if not Audit_Private then
                  Audit_Private := True;
                  for Peer in 0 .. Serving_CPUs - 1 loop Kick (Peer); end loop;
               end if;
               if (for some Peer in 0 .. Serving_CPUs - 1 => not Wire.CPUs (Peer).Private_Audited) then
                  Locks.Release (Guard);
                  Idle_Until_Interrupt;
                  goto Next_Round;
               end if;
               HAL.Console.Line ("AXIOM:MMU:OWNER-VIEWS:PASS");
               HAL.Console.Line ("AXIOM:SCHED:OWNER-THREAD-SYNC:PASS");
               HAL.Console.Line ("AXIOM:PROC:OWNER-LIFECYCLE:PASS");
               HAL.Console.Line ("AXIOM:PROC:OWNER-WAIT-IPC:PASS");
               HAL.Console.Line ("AXIOM:JOBS:OWNER-ADMISSION:PASS");
               HAL.Console.Line ("AXIOM:SCHED:ADMISSION-INBOX:PASS");
               HAL.Console.Line ("AXIOM:MMU:OWNER-FAULT:PASS");
               HAL.Console.Line ("AXIOM:MMU:PAGE-DOMAINS:PASS");
               HAL.Console.Line ("AXIOM:SCHED:MIXED:PASS");
               HAL.Console.Line ("AXIOM:KTHREAD:MANAGED-PREEMPT:PASS");
               HAL.Console.Line ("AXIOM:SCHED:RESIDENT:PASS");
               if Serving_CPUs > 1 then
                  HAL.Console.Line ("AXIOM:SCHED:BALANCE-BUSY:PASS");
                  HAL.Console.Line ("AXIOM:PROC:REMOTE-LIFECYCLE:PASS");
                  HAL.Console.Line ("AXIOM:KTHREAD:AUTO-MIGRATE:PASS");
                  HAL.Console.Line ("AXIOM:PROC:CROSS-OWNER-WAIT-IPC:PASS");
                  if IO_Owner /= Bootstrap_CPU and then Block.Interrupts_Enabled then
                     if not Remote_IO_IRQ then HAL.Console.Panic ("missing remote VFS IRQ completion"); end if;
                     HAL.Console.Line ("AXIOM:VFS:REMOTE-OWNER-IRQ:PASS");
                  end if;
                  HAL.Console.Line ("AXIOM:MMU:REMOTE-VM:PASS");
                  HAL.Console.Line ("AXIOM:MMU:REMOTE-THREAD-STACK:PASS");
                  HAL.Console.Line ("AXIOM:VFS:REMOTE-COPY-OUT:PASS");
                  HAL.Console.Line ("AXIOM:SCHED:REMOTE-SPAWN:PASS");
               end if;
               Locks.Release (Guard);
               Announced := True;
               HAL.Console.Line ("AXIOM:KERNEL:READY");
               if State.Files.Root_Volume.Data_Write then
                  Console_Enabled := True;
                  Kick (IO_Owner);
                  goto Next_Round;
               end if;
            end if;
            if Wire.Inboxes (CPU).Admissions.Count = 0 and then Wire.Inboxes (CPU).Replies.Count = 0 and then Wire.Inboxes (CPU).Memory_Requests.Count = 0 and then
              Wire.Inboxes (CPU).Orphans.Count = 0 and then
              (not Owns_IO or else Wire.IO_Inbox.Count = 0) then
               Idle_Until_Interrupt;
            end if;
            goto Next_Round;
         end if;
         Fair.Pick (Plan.Queue, Entity, Result, Yield_Running => Yielded /= Fair.No_Entity);
         exit when Result /= Success;
         if Yielded /= Fair.No_Entity and then Yielded /= Entity then Plan.Yield_Switched := True; end if;
         Yielded := Fair.No_Entity;
         if Resident then
            declare Target : constant CPU_Request := Donation_Target (CPU, Fair.Count (Plan.Queue), True);
            begin
               if Fibers.Dispatch (CPU, Plan.Queue'Access, Entity, (if Target = No_CPU then CPU else Target)) then
                  Summary.Runnable_Count := Fair.Count (Plan.Queue);
                  Kick (Bootstrap_CPU);
                  goto Next_Round;
               end if;
            end;
         end if;
         if Resident then Selected := Pick_Thread (CPU, Entity);
         else
            Locks.Acquire (Guard);
            Selected := Pick_Thread (CPU, Entity);
            Locks.Release (Guard);
         end if;
         if Selected = null then Result := Corrupt; exit; end if;
         declare Task_State : Thread renames Selected.all;
            Registers : constant Execution_Access := Execution_For (Task_State);
            Is_Child : constant Boolean := Selected /= Plan.Threads (1)'Access and then
              Selected /= Plan.Threads (2)'Access and then not Plan.Shared;
            begin
               Local.Current := Task_State.Id;
               if Resident then
                  Slot := Process.Table.Slot_Of (Local.Current);
                  Root := Task_State.Root;
                  Entry_Point := Task_State.Entry_Point;
                  Argument := Task_State.Argument;
                  Stack := Task_State.Stack;
               else
                  Locks.Acquire (Guard);
                  Slot := Process.Table.Resolve (Processes, Local.Current);
                  if Task_State.Owner /= 0 then
                     Result := (if Slot /= 0 and then Processes.Entries (Slot).State = Process.Running then Success else Corrupt);
                  else Process.Table.Start (Processes, Local.Current, Result); end if;
                  if Result = Success then
                     Root := Processes.Entries (Slot).Hardware_Root;
                     Entry_Point := (if Task_State.Owner /= 0 then Groups (Slot).Threads (Task_State.Owner).Entry_Point
                                     else Processes.Entries (Slot).Entry_Point);
                     Stack := (if Task_State.Owner /= 0 then Task_State.Stack else Processes.Entries (Slot).Stack_Top);
                  end if;
                  Argument := (if Task_State.Owner /= 0 or else Is_Child then Task_State.Argument
                               elsif Selected = Plan.Threads (2)'Access then 1 else 0);
                  Locks.Release (Guard);
               end if;
               exit when Result /= Success;
               Local.Faulted := False; Local.Fault_Address := 0;
               Local.Resident_Run := Resident;
               Local.Shared_Run := Task_State.Owner /= 0; Local.Thread_Exited := False;
               Local.Wait_Mutex := 0; Local.Wait_Thread := 0; Local.Wait_Reply := False;
               Local.Wait_Child := Process.Kernel_PID;
               Local.Yielding := False;
               Local.Move_To := No_CPU;
               Local.Current_Thread := Task_State.Owner;
               Local.Current_Task := Selected;
               Local.Active_Frame := Raw.Number (Registers.Frame'Address);
               HAL.Context.Restore_Extended (Raw.Number (Registers.Extended'Address));
               Publish_Root (Slot, Root);
               if not (Plan.Shared and then CPU = 1 and then Task_State.Owner = Plan.Copies + 1 and then
                       Summary.Shootdown_Count = 0) then
                  HAL.Timer.Arm;
               end if;
               if Resident and then Bootstrap then Resident_User_Dispatches := Resident_User_Dispatches + 1; end if;
               if Resident and then Task_State.Id = Resident_Entry and then Task_State.Owner <= 1 then Resident_Entry_CPU := CPU; end if;
               Value := HAL.Context.Enter_User (Entry_Point, Stack,
                 (if Task_State.Saved then Local.Active_Frame else 0), Argument);
               if Plan.Check_Read and then Blocked_Requests /= 0 and then Argument = 1 then Read_Peer_Ran := True; end if;
               HAL.Timer.Stop;
               if Wire.CPUs (This_CPU).Active_Root /= 0 then Leave_Root; end if;
               HAL.Context.Save_Extended (Raw.Number (Registers.Extended'Address));
               Local.Active_Frame := 0;
               Local.Current := Process.Kernel_PID;
               Local.Current_Task := null;
               Local.Shared_Run := False;
               Local.Resident_Run := False;
               if Value = HAL.Context.Parked and then Local.Yielding then
                  Task_State.Saved := True;
                  Yielded := Entity;
                  if not Resident and then Task_State.Owner = 0 then
                     Locks.Acquire (Guard);
                     Process.Table.Preempt (Processes, Task_State.Id, Result);
                     Locks.Release (Guard);
                  end if;
                  goto Next_Round;
               end if;
               if Value = HAL.Context.Parked and then Local.Wait_Child /= Process.Kernel_PID then
                  Task_State.Saved := True;
                  Task_State.Waiting_Child := Local.Wait_Child;
                  if not Resident and then Task_State.Owner = 0 then
                     Locks.Acquire (Guard);
                     Process.Table.Block (Processes, Task_State.Id, Result);
                     Locks.Release (Guard);
                  end if;
                  if Result = Success then Fair.Remove (Plan.Queue, Entity, Result); end if;
                  Task_State.Entity := Fair.No_Entity;
                  goto Next_Round;
               end if;
               if Value = HAL.Context.Parked and then Local.Wait_Reply then
                  Task_State.Saved := True;
                  Blocked_Requests := Blocked_Requests + 1;
                  if Plan.Check_Read and then Blocked_Requests > 1 then IO_Overlap := True; end if;
                  Fair.Remove (Plan.Queue, Entity, Result);
                  Task_State.Entity := Fair.No_Entity;
                  if Result = Success then
                     if not Resident and then Task_State.Owner = 0 then
                        Locks.Acquire (Guard);
                        Process.Table.Block (Processes, Task_State.Id, Result);
                        Locks.Release (Guard);
                     end if;
                     if Result = Success then
                        declare
                           Device_Request : constant Boolean :=
                             Task_State.Request.Operation not in Resolve_Miss | User_Call;
                        begin
                           Submit_Request (Selected, CPU);
                           if Owns_IO and then Device_Request then Service_IO; end if;
                        end;
                     end if;
                  end if;
                  Give_Peer_Turn := Plan.Check_Read and then Fair.Count (Plan.Queue) /= 0;
                  goto Next_Round;
               end if;
               if Resident then
                  if Local.Thread_Exited or else Local.Faulted or else Value = HAL.Context.Parked then
                     Fair.Remove (Plan.Queue, Entity, Result);
                     Task_State.Entity := Fair.No_Entity;
                     if Result = Success then
                        Summary.Assigned := Summary.Assigned - 1;
                        if Local.Thread_Exited or else Local.Faulted then
                           Post_Retirement (Selected, (if Task_State.Owner = 0 then Retire_Process else Retire_Stack), U32 (Value));
                        elsif Local.Move_To /= No_CPU then
                           Task_State.Saved := True;
                           HAL.Context.Set_User_Return (Raw.Number (Registers.Frame'Address), U64 (Local.Move_To));
                           Move_Execution (Task_State, Local.Move_To);
                        else Result := Corrupt; end if;
                     end if;
                  elsif Value in HAL.Context.Preempted | HAL.Context.Device_Ready then
                     Task_State.Saved := True;
                     if Value = HAL.Context.Preempted then
                        Task_State.Interrupted := True;
                        Fair.Tick (Plan.Queue);
                     end if;
                  else Result := Corrupt; end if;
                  goto Next_Round;
               end if;
               if Task_State.Owner /= 0 then
                  declare
                     Group : Thread_Group renames Groups (Slot);
                     Control : Thread_Control renames Group.Threads (Task_State.Owner);
                  begin
                  if Local.Thread_Exited or else Local.Faulted then
                     Locks.Acquire (Guard);
                     Fair.Remove (Plan.Queue, Entity, Result);
                     Task_State.Entity := Fair.No_Entity;
                     Control.Code := U32 (Value);
                     Control.State := Finished;
                     Group.Live := Group.Live - 1;
                     if Control.Joiner /= 0 then Kick (Group.Threads (Control.Joiner).Context.CPU); end if;
                     Locks.Release (Guard);
                     if Task_State.Owner = 1 and then (Local.Faulted or else Value /= 0) then
                        HAL.Console.Put ("shared user exit code="); HAL.Console.Hex (Value); HAL.Console.Line ("");
                        Result := Corrupt;
                     end if;
                  elsif not Local.Faulted and then not Local.Thread_Exited and then Value = HAL.Context.Parked then
                     Task_State.Saved := True;
                     Task_State.Waiting_For := Local.Wait_Mutex;
                     Task_State.Joining := Local.Wait_Thread;
                     Fair.Remove (Plan.Queue, Entity, Result);
                     Task_State.Entity := Fair.No_Entity;
                     if Result = Success and then Local.Move_To /= No_CPU then
                        Locks.Acquire (Guard);
                        HAL.Context.Set_User_Return (Raw.Number (Registers.Frame'Address), U64 (Local.Move_To));
                        Task_State.CPU := Local.Move_To;
                        Task_State.Migrated_At := HAL.Clock.Now;
                        Group.Migrations := Group.Migrations + 1;
                        Control.State := Pending;
                        Kick (Local.Move_To);
                        Locks.Release (Guard);
                     end if;
                  elsif not Local.Faulted and then not Local.Thread_Exited and then
                    Value in HAL.Context.Preempted | HAL.Context.Device_Ready then
                     Task_State.Saved := True;
                     if Value = HAL.Context.Preempted then
                        Task_State.Interrupted := True;
                        Fair.Tick (Plan.Queue);
                     end if;
                  else
                     Result := Corrupt;
                  end if;
                  end;
                  goto Next_Round;
               end if;
               Locks.Acquire (Guard);
               if Processes.Entries (Slot).State = Process.Zombie then
                  Code := Processes.Entries (Slot).Exit_Code;
                  Reparent_Children (Task_State.Id);
                  if Is_Child and then Processes.Entries (Slot).Parent /= Process.Kernel_PID then
                     Release_Process_Memory (Task_State.Id);
                  else
                     Reap (Task_State.Id, Code);
                  end if;
                  Task_State.Waiting_Child := Process.Kernel_PID;
                  Task_State.Id := Process.Kernel_PID;
                  Fair.Remove (Plan.Queue, Entity, Result);
                  Task_State.Entity := Fair.No_Entity;
                  if not Is_Child and then (Local.Faulted /= Plan.Expect_Fault or else
                    (not Plan.Expect_Fault and then (Value /= 0 or else Code /= 0)) or else
                    (Plan.Expect_Fault and then (Code /= 128 or else Local.Fault_Address /= Plan.Expected_Address)))
                  then
                     HAL.Console.Put ("user exit code="); HAL.Console.Hex (U64 (Code)); HAL.Console.Line ("");
                     Result := Corrupt;
                  end if;
               elsif Value in HAL.Context.Preempted | HAL.Context.Device_Ready then
                  Task_State.Saved := True;
                  Process.Table.Preempt (Processes, Task_State.Id, Result);
                  if Value = HAL.Context.Preempted then
                     Task_State.Interrupted := True;
                     Fair.Tick (Plan.Queue);
                  end if;
               else
                  Result := Corrupt;
               end if;
               Locks.Release (Guard);
         end;
         <<Next_Round>>
         null;
      end loop;
      if Plan.Shared and then Result /= Success then
         Locks.Acquire (Guard);
         HAL.Console.Put ("shared scheduler CPU="); HAL.Console.Hex (U64 (CPU));
         HAL.Console.Put (" status="); HAL.Console.Hex (U64 (Status'Pos (Result))); HAL.Console.Line ("");
         Locks.Release (Guard);
      end if;
      for Index in 1 .. Plan.Copies loop
         if not Plan.Shared and then Plan.Copies > 1 and then not Plan.Check_Read and then
           not Plan.Threads (Index).Interrupted and then
           Result = Success then
            Result := Corrupt;
         end if;
      end loop;
   end Run_Scheduler;

   procedure Run_Plan_On_CPU (CPU : SMP.CPU_Index; Participants : U64; Result : out Status) is
   begin
      Run_Scheduler (CPU, Participants, Result, Resident => False);
   end Run_Plan_On_CPU;

   procedure Run_Resident with No_Return;
   procedure Run_Resident is
      Result : Status;
   begin
      Run_Scheduler (This_CPU, U64 (Serving_CPUs), Result, Resident => True);
      HAL.Console.Panic ("resident scheduler stopped: " & Status'Image (Result));
   end Run_Resident;

   procedure Start_Resident_Scheduler (CPU : Runtime_CPU) with No_Return;
   procedure Start_Resident_Scheduler (CPU : Runtime_CPU) is
      Boot_Frame : aliased U64;
   begin
      HAL.Context.Start_Kernel (Raw.Number (Boot_Frame'Address), Private_Base (CPU) + Private_State_Offset,
                                Raw.Number (Run_Resident'Address));
      HAL.Console.Panic ("returned to bootstrap stack");
   end Start_Resident_Scheduler;

   procedure Run_Resident_Peer (CPU : SMP.CPU_Index; Participants : U64; Result : out Status) is
      pragma Unreferenced (Participants, Result);
   begin
      Enter_Owner_View (CPU);
      Start_Resident_Scheduler (CPU);
   end Run_Resident_Peer;

   procedure Execute (Info : Boot.Protocol.Boot_Info; Path : String;
                       Expect_Fault : Boolean; Result : out Status;
                       Expected_Address : U64 := 0; Copies : Positive := 1;
                       Participants : Positive := 1; Shared : Boolean := False; Check_Read : Boolean := False;
                       May_Edit_Files : Boolean := False; Check_Child_Wait : Boolean := False) is
      Jobs : array (SMP.CPU_Index) of SMP.Work.Ticket := (others => SMP.Work.Invalid_Ticket);
      Available : constant Natural := State.Pages.Available;
      Started : Boolean := False;
      Peer_Result : Status;
      Group : Process.PID := Process.Kernel_PID;
      Results, Test_Cell : U64;
      Slot : Natural;
      Rights : Memory.Virtual.Permissions;
      use type SMP.Work.Ticket;
   begin
      Ready_CPUs := 0;
      Result := Success;
      if Check_Read then
         Open_Wakes := 0; Read_Wakes := 0; Local_Read_Resumes := 0;
         Read_Batches := 0;
         Read_Peer_Ran := False; IO_Overlap := False;
      end if;
      if Shared then
         Remote_Read_Resumes := 0;
         Remote_Edit_Resumes := 0;
         Remote_Edit_Unsupported := False;
         Load (Info, Path, Group, Result, Participants * Copies, May_Edit_Files);
         if Result = Success then
            Process.Table.Start (Processes, Group, Result);
            Slot := Process.Table.Resolve (Processes, Group);
            declare Control : Thread_Group renames Groups (Slot);
            begin
               Control.Threads := (others => (others => <>));
               Control.Mutexes := (others => (others => <>));
               Control.Limit := Participants * Copies;
               Control.CPU_Count := Participants;
               Control.Live := 1;
               Control.Parks := 0;
               Control.Joins := 0;
               Control.Migrations := 0;
               Reset_Context (Children (Slot), Group, State.CPUs.Bootstrap, 1, 0);
               Children (Slot).Stack := Stack_Top (0);
               Control.Threads (1) := (State => Pending, Context => Children (Slot)'Access,
                                      Entry_Point => Processes.Entries (Slot).Entry_Point, others => <>);
            end;
            if Result = Success and then May_Edit_Files then
               HAL.MMU.Query_Page (Processes.Entries (Slot).Hardware_Root,
                                   Thread_Probe.Results_Page, Results, Rights, Result);
               if Result = Success then Raw.Store64 (Results + Thread_Probe.Edit_Slot * 8, 1); end if;
            end if;
         end if;
      end if;
      for CPU in 0 .. Participants - 1 loop
         exit when Result /= Success;
         Fair.Initialize (Plans (CPU).Queue);
         Plans (CPU).Expect_Fault := Expect_Fault;
         Plans (CPU).Expected_Address := Expected_Address;
         Plans (CPU).Copies := Copies;
         Plans (CPU).Yield_Switched := False;
         Plans (CPU).Child_Wait_Resumed := False;
         Plans (CPU).Shared := Shared;
         Plans (CPU).Probe_Group := (if Shared then Slot else 0);
         Plans (CPU).Check_Read := Check_Read;
         if not Shared then
            for Task_State of Plans (CPU).Threads (1 .. Copies) loop
               declare Id : Process.PID;
               begin
                  Load (Info, Path, Id, Result, May_Edit_Files => May_Edit_Files);
                  if Result = Success then
                     Reset_Context (Task_State, Id, CPU, 0, 0);
                     Fair.Enqueue (Plans (CPU).Queue, Fair.Weight_Unit, 1, Task_State.Entity, Result);
                  end if;
               end;
               exit when Result /= Success;
            end loop;
         end if;
         exit when Result /= Success;
      end loop;
      if Result = Success then
         for CPU in 1 .. Participants - 1 loop
            SMP.Work.Submit (CPU, Run_Plan_On_CPU'Access, U64 (Participants), Jobs (CPU), Result);
            Started := True;
            exit when Result /= Success;
         end loop;
         if Result = Success then Run_Plan_On_CPU (State.CPUs.Bootstrap, U64 (Participants), Result); end if;
         for CPU in 1 .. Participants - 1 loop
            if Jobs (CPU) /= SMP.Work.Invalid_Ticket then
               SMP.Work.Wait (Jobs (CPU), 30_000_000, Peer_Result);
               if Peer_Result = Timed_Out then HAL.Console.Panic ("SMP user scheduler deadline"); end if;
               if Result = Success then Result := Peer_Result; end if;
            end if;
         end loop;
      end if;
      if Check_Read and then Result = Success and then
        (Open_Wakes = 0 or else Local_Read_Resumes /= Copies or else
         Read_Batches = 0 or else not Read_Peer_Ran or else not IO_Overlap) then
         HAL.Console.Put ("VFS probe open="); HAL.Console.Hex (U64 (Open_Wakes));
         HAL.Console.Put (" read="); HAL.Console.Hex (U64 (Read_Wakes));
         HAL.Console.Put (" read resumes="); HAL.Console.Hex (U64 (Local_Read_Resumes));
         HAL.Console.Put (" read batches="); HAL.Console.Hex (U64 (Read_Batches));
         HAL.Console.Line (if Read_Peer_Ran then " peer ran" else " peer did not run");
         if not IO_Overlap then HAL.Console.Line ("no simultaneous same-CPU I/O waiters"); end if;
         Result := Corrupt;
      end if;
      if Result /= Success then Cancel_Requests; end if;
      if Result = Success and then Check_Child_Wait then
         if Plans (State.CPUs.Bootstrap).Child_Wait_Resumed then
            HAL.Console.Line ("AXIOM:USER:PROCESS-WAIT:PASS");
         else
            Result := Corrupt;
         end if;
      end if;
      if Shared and then Result = Success then
         if Participants > 1 and then Block.Interrupts_Enabled and then Remote_Read_Resumes = 0 then
            HAL.Console.Line ("missing remote VFS completion");
            Result := Corrupt;
         end if;
         if May_Edit_Files and then not Remote_Edit_Unsupported then
            if Remote_Edit_Resumes /= 3 then
               HAL.Console.Line ("missing remote VFS metadata completion");
               Result := Corrupt;
            else
               HAL.Console.Line ("AXIOM:VFS:IRQ-EDIT-REMOTE:PASS");
            end if;
         end if;
      end if;
      if Shared and then Result = Success then
         Slot := Process.Table.Resolve (Processes, Group);
         if not Plans (State.CPUs.Bootstrap).Yield_Switched or else Groups (Slot).Parks = 0 or else
           Groups (Slot).Joins = 0 or else Groups (Slot).Migrations < Participants - 1 then
            HAL.Console.Line ("missing shared thread lifecycle event");
            Result := Corrupt;
         else
            HAL.MMU.Query_Page (Processes.Entries (Slot).Hardware_Root,
                                Thread_Probe.Test_Mapping, Test_Cell, Rights, Result);
            if Result = Success and then Raw.Load64 (Test_Cell) /= U64 (Participants * Copies - 1) then
               HAL.Console.Line ("wrong shared mutex total");
               Result := Corrupt;
            end if;
         end if;
      end if;
      if Shared and then Result = Success then
         HAL.MMU.Query_Page (Processes.Entries (Slot).Hardware_Root,
                             Thread_Probe.Results_Page, Results, Rights, Result);
         if Result = Success and then (not Rights.User or else not Rights.Writable) then Result := Corrupt; end if;
         if Result = Success then
            for Index in 0 .. Participants * Copies - 1 loop
               if Raw.Load64 (Results + U64 (Index + Thread_Probe.Slots_First) * 8) /=
                 Thread_Probe.Expected + U64 (Index) then
                  HAL.Console.Line ("wrong shared thread result");
                  Result := Corrupt;
                  exit;
               end if;
            end loop;
         end if;
      end if;
      if Group /= Process.Kernel_PID then
         Slot := Process.Table.Resolve (Processes, Group);
         Groups (Slot).Live := 0;
         Children (Slot).Id := Process.Kernel_PID;
         Children (Slot).Entity := Fair.No_Entity;
         Abort_Process (Group);
      end if;
      for CPU in 0 .. Participants - 1 loop
         for Task_State of Plans (CPU).Threads loop
            if Task_State.Id /= Process.Kernel_PID then
               if not Shared then
                  Reparent_Children (Task_State.Id);
                  Abort_Process (Task_State.Id);
               end if;
               Task_State.Id := Process.Kernel_PID;
               Task_State.Entity := Fair.No_Entity;
            end if;
         end loop;
      end loop;
      if not Shared then
         for Task_State of Children loop
            if Task_State.Id /= Process.Kernel_PID then
               if Result = Success then Result := Corrupt; end if;
               Reparent_Children (Task_State.Id);
               Abort_Process (Task_State.Id);
               Task_State.Id := Process.Kernel_PID;
               Task_State.Entity := Fair.No_Entity;
               Task_State.Waiting_Child := Process.Kernel_PID;
            end if;
         end loop;
      end if;
      if State.Pages.Available /= Available then HAL.Console.Panic ("process page reclamation"); end if;
      if Started and then Result = Success and then not Shared then HAL.Console.Line ("AXIOM:USER:SMP:PASS"); end if;
   end Execute;

   procedure Run (Info : Boot.Protocol.Boot_Info; Result : out Status) is
      Node : VFS.Node_Id;
      Stack : U64;
      Job : SMP.Work.Ticket;
      Backing_Minimum : constant U64 := U64'Max (Thread_Probe.Results_Page + Page_Size, Stack_Top (Thread_Id'Last - 1));
      Participants : constant Positive := Natural'Max (1, Natural'Min (State.CPUs.Count, Max_Runtime_CPUs));
   begin
      Process.Table.Initialize (Processes);
      Saved_Info := Info;
      Devices.Prepare_Entropy (Result);
      if Result /= Success then return; end if;
      Memory.Physical.Allocate_Below (State.Pages, Positive (HAL.MMU.Owner_Identity_Hole / Page_Size), HAL.MMU.Identity_Block,
                                      HAL.MMU.Kernel_Identity_Limit, Memory.Physical.Kernel, Owner_Backing, Result,
                                      Minimum => Backing_Minimum);
      if Result /= Success then return; end if;
      Raw.Zero (Owner_Backing, HAL.MMU.Owner_Identity_Hole);
      Kernel_Root_Pages := State.Pages.Available;
      HAL.MMU.Create (State.Pages, Info, Kernel_Root, Result, Identity_Hole => Owner_Backing);
      if Result /= Success then return; end if;
      Protect_Kernel (State.Pages, Kernel_Root, Result);
      if Result /= Success then return; end if;
      Kernel_Root_Pages := Kernel_Root_Pages - State.Pages.Available;
      -- VFS cache initialization has a 32 KiB bounded node temporary, in
      -- addition to syscall and filesystem frames. Do not reuse the small AP
      -- stack size for this deeper synchronous call chain.
      for CPU in 0 .. Participants - 1 loop
         Memory.Physical.Allocate (State.Pages, Trap_Stack_Pages, Page_Size, Memory.Physical.Kernel, Stack, Result);
         if Result /= Success then return; end if;
         Boot_CPUs (CPU).Trap_Stack := Stack + Trap_Stack_Bytes;
      end loop;
      Initialize_CPU (State.CPUs.Bootstrap, 0, Result);
      if Result /= Success then return; end if;
      HAL.Timer.Arm;
      HAL.Clock.Delay_US (20_000);
      HAL.Interrupts.Wait_For_Interrupt;
      HAL.Timer.Stop;
      HAL.Console.Line ("AXIOM:SCHED:IDLE-PENDING:PASS");
      Drivers.Virtio_Block.Enable_Interrupts (State.CPUs.CPUs (State.CPUs.Bootstrap).Hardware_Id, Result);
      if HAL.Interrupts.Block_Supported then
         if Result /= Success then return; end if;
         Memory.Physical.Allocate (State.Pages, IO_Stack_Pages, Page_Size, Memory.Physical.Kernel, IO_Stack, Result);
         if Result /= Success then return; end if;
         IO_Stack := IO_Stack + IO_Stack_Pages * Page_Size;
      elsif Result /= Unsupported then
         Result := Corrupt; return;
      end if;
      Devices.Check_Entropy_Interrupts (Result);
      if Result /= Success then return; end if;
      for CPU in 1 .. Participants - 1 loop
         SMP.Work.Submit (CPU, Initialize_CPU'Access, 0, Job, Result);
         if Result /= Success then return; end if;
         SMP.Work.Wait (Job, 5_000_000, Result);
         if Result /= Success then return; end if;
      end loop;
      Memory_Domains := Participants;
      HAL.Console.Line ("AXIOM:MMU:HARDWARE:PASS");
      Check_High_Translation (Info);
      Check_Leaf_Rollback (Info);
      VFS.Mounts.Mount_Tmpfs (State.Files, "/dev", Result);
      if Result /= Success then return; end if;
      VFS.Tmpfs.Create (State.Files, "/dev/console", VFS.Character_Device, Node, Result);
      if Result /= Success then return; end if;
      VFS.Tmpfs.Create (State.Files, "/tmp/user-data", VFS.Regular, Node, Result);
      if Result /= Success then return; end if;
      Execute (Info, "/bin/init", False, Result, Check_Child_Wait => Block.Interrupts_Enabled);
      if Result /= Success then return; end if;
      if HAL.Interrupts.Block_Supported then
         if Drivers.Virtio_Block.Interrupt_Completions = 0 then Result := Corrupt; return; end if;
         HAL.Console.Line ("AXIOM:BLOCK:IRQ:PASS");
         Devices.Check_Interrupt_Read (Result);
         if Result /= Success then return; end if;
         Execute (Info, "/bin/block-wait-probe", False, Result, Copies => 2, Check_Read => True);
         if Result /= Success then return; end if;
         HAL.Console.Line ("AXIOM:VFS:IRQ-OPEN:PASS");
         HAL.Console.Line ("AXIOM:VFS:IRQ-MULTIWAIT:PASS");
         HAL.Console.Line ("AXIOM:VFS:IRQ-READ-BATCH:PASS");
         HAL.Console.Line ("AXIOM:VFS:IRQ-WAKE:PASS");
         HAL.Console.Line ("AXIOM:VFS:IRQ-RESCHEDULE:PASS");
      end if;
      if State.Files.Root_Volume.Data_Write then
         Execute (Info, "/bin/persist-probe", False, Result, May_Edit_Files => True);
         if Result /= Success then return; end if;
         HAL.Console.Line ("AXIOM:USER:PERSIST:PASS");
      end if;
      VFS.Mounts.Unmount (State.Files, "/tmp", Result);
      if Result /= Success then return; end if;
      HAL.Console.Line ("AXIOM:USER:HANDLES:PASS");
      HAL.Console.Line ("AXIOM:USER:SYSCALL:PASS");
      Execute (Info, "/bin/preempt-probe", False, Result, Copies => 2);
      if Result /= Success then return; end if;
      HAL.Console.Line ("AXIOM:USER:PREEMPT:PASS");
      HAL.Console.Line ("AXIOM:USER:FP-CONTEXT:PASS");
      Fibers.Check (Participants, Result);
      if Result /= Success then return; end if;
      if Extended_Mode = 2 then HAL.Console.Line ("AXIOM:CPU:AVX-CONTEXT:PASS"); end if;
      if Participants > 1 then
         Execute (Info, "/bin/preempt-probe", False, Result, Copies => 2, Participants => Participants);
         if Result /= Success then return; end if;
      end if;
      Execute (Info, "/bin/shared-preempt-probe", False, Result, Copies => 2,
               Participants => Participants, Shared => True,
               May_Edit_Files => Participants > 1 and then IO_Stack /= 0 and then State.Files.Root_Volume.Data_Write and then
                 State.Files.Root_Volume.Kind in Storage.EXT3 | Storage.EXT4);
      if Result /= Success then return; end if;
      if Participants > 1 then
         if Wire.CPUs (1).Shootdown_Count = 0 then
            HAL.Console.Line ("missing remote TLB shootdown");
            Result := Corrupt;
            return;
         end if;
         HAL.Console.Line ("AXIOM:MMU:IPI-SHOOTDOWN:PASS");
         HAL.Console.Line ("AXIOM:USER:MIGRATE:PASS");
         if Block.Interrupts_Enabled then HAL.Console.Line ("AXIOM:VFS:IRQ-REMOTE:PASS"); end if;
      end if;
      HAL.Console.Line ("AXIOM:USER:THREADS:PASS");
      HAL.Console.Line ("AXIOM:USER:DEMAND-SHARED:PASS");
      HAL.Console.Line ("AXIOM:USER:YIELD:PASS");
      HAL.Console.Line ("AXIOM:USER:THREAD-JOIN:PASS");
      HAL.Console.Line ("AXIOM:USER:MUTEX:PASS");
      Execute (Info, "/bin/isolation-probe", True, Result, 16#100000#);
      if Result /= Success then return; end if;
      HAL.Console.Line ("AXIOM:USER:ISOLATION:PASS");
      Execute (Info, "/bin/memory-probe", True, Result, Memory.Spaces.User_First);
      if Result /= Success then return; end if;
      HAL.Console.Line ("AXIOM:USER:PROTECT:PASS");
      Execute (Info, "/bin/unmap-probe", True, Result, Memory.Spaces.User_First + Page_Size);
      if Result /= Success then return; end if;
      HAL.Console.Line ("AXIOM:USER:UNMAP:PASS");
      HAL.Console.Line ("AXIOM:USER:RECLAIM:PASS");
      Serving_CPUs := Participants;
   end Run;

   procedure Check_Resident_Fiber (Argument : U64) is
      pragma Unreferenced (Argument);
      Probe_Lock, Inner_Lock : Locks.Spinlock;
      Started, Before : U64;
   begin
      Locks.Acquire (Probe_Lock);
      Before := Resident_User_Dispatches;
      Locks.Acquire (Inner_Lock);
      HAL.Clock.Delay_US (20_000);
      Locks.Release (Inner_Lock);
      if Resident_User_Dispatches /= Before then HAL.Console.Panic ("preemption under a nested spinlock"); end if;
      Locks.Release (Probe_Lock);
      Started := HAL.Clock.Now;
      while Resident_User_Dispatches = Before loop
         if HAL.Clock.Now - Started >= 5_000_000 then HAL.Console.Panic ("resident fiber was not preempted"); end if;
         HAL.CPU.Pause;
      end loop;
      Resident_Fiber_Interleaved := True;
   end Check_Resident_Fiber;

   procedure Serve is
      Bootstrap : constant SMP.CPU_Index := State.CPUs.Bootstrap;
      Job : SMP.Work.Ticket;
      Result : Status;
   begin
      Prepare_Owner_Views;
      Enter_Owner_View (Bootstrap);
      Partition_Pages (Result);
      if Result /= Success then HAL.Console.Panic ("physical allocation domains: " & Status'Image (Result)); end if;
      Resident_Free_Kernel := Available_Kernel_Pages;
      Resident_Open_References := 0;
      for Node of State.Files.Nodes loop Resident_Open_References := Resident_Open_References + Node.Open_Count; end loop;
      for CPU in 0 .. Serving_CPUs - 1 loop
         Resident_Free_Pages (CPU) := Page_Pools (CPU).Available;
         Wire.CPUs (CPU).Free_Page_Summary := Resident_Free_Pages (CPU);
         Jobs.Initialize (Job_Owners (CPU));
         Jobs.Set_Page_Limit (Job_Owners (CPU), U64 (Resident_Free_Pages (CPU)));
      end loop;
      Fibers.Start_Service (Serving_CPUs, Result);
      if Result /= Success then HAL.Console.Panic ("resident fiber service"); end if;
      Read_Image ("/bin/init", Boot_Image, Boot_Image_Length, Result, (others => <>));
      if Result /= Success then HAL.Console.Panic ("resident init read"); end if;
      if Serving_CPUs > 1 then
         IO_Owner := Serving_CPUs - 1;
         if Block.Interrupts_Enabled then
            Block.Set_Completion_Owner (U64 (IO_Owner), State.CPUs.CPUs (IO_Owner).Hardware_Id, Result);
            if Result /= Success then HAL.Console.Panic ("block completion owner handoff"); end if;
         end if;
      end if;
      Queue_Boot_Image (2 ** 31, Bootstrap, Resident_Entry, Result);
      if Result /= Success then HAL.Console.Panic ("resident init admission"); end if;
      Fibers.Submit (Check_Resident_Fiber'Access, 0, Bootstrap, Result);
      if Result /= Success then HAL.Console.Panic ("resident fiber admission"); end if;
      Ready_CPUs := 0;
      if Serving_CPUs > 1 and then (for some Peer in 1 .. Serving_CPUs - 1 =>
         SMP.Topology.Distance_Rank (State.CPUs, Bootstrap, Peer) = 3) then
         HAL.Console.Line ("AXIOM:SCHED:FIRMWARE-LOCALITY:PASS");
      end if;
      for CPU in 1 .. Serving_CPUs - 1 loop
         SMP.Work.Submit (CPU, Run_Resident_Peer'Access, U64 (Serving_CPUs), Job, Result);
         if Result /= Success then HAL.Console.Panic ("resident AP launch"); end if;
      end loop;
      Start_Resident_Scheduler (Bootstrap);
   end Serve;
end AxiomOS.Kernel.Users;
