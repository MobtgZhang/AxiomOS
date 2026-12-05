with Ada.Text_IO;
with AxiomOS.Types; use AxiomOS.Types;
with AxiomOS.Process;
with AxiomOS.Process.Domains;
with AxiomOS.Jobs;
package body Test_Domains is
   use AxiomOS;
   use AxiomOS.Process.Domains;
   use type U64, Jobs.Job_Id, Domain_Id;

   procedure Run is
      Table : AxiomOS.Process.Domains.Table;
      First, Second : Domain_Id;
      S : Status;
      Bound : Limits;
      Job : Jobs.Manager;
      Program : String (1 .. Jobs.Max_Program);
      Program_Length : Natural;
      Job_Pages : U64;
      Id : Jobs.Job_Id;
      Code : U32;
   begin
      Initialize (Table);
      pragma Assert (Count (Table) = 0);

      Bound := (Pages => 10, Handles => 2, Threads => 0, Weight => 100);
      Create (Table, Bound, First, S);
      pragma Assert (S = Success and First /= No_Domain);
      Create (Table, (Pages => 0, Handles => 0, Threads => 0,
                              Weight => 0), Second, S);
      pragma Assert (S = Invalid_Argument); -- zero weight refused
      Create (Table, (Pages => 0, Handles => 0, Threads => 0,
                              Weight => 50), Second, S);
      pragma Assert (S = Success);
      pragma Assert (Count (Table) = 2);

      --  Bounded charge and refund; going past the bound is refused as a
      --  whole, never partially charged.
      Charge (Table, First, Pages, 6, S);
      pragma Assert (S = Success);
      pragma Assert (Holding (Table, First, Pages) = 6);
      Charge (Table, First, Pages, 5, S);
      pragma Assert (S = Out_Of_Memory);
      pragma Assert (Holding (Table, First, Pages) = 6);
      Charge (Table, First, Handles, 2, S);
      pragma Assert (S = Success);
      Charge (Table, First, Handles, 1, S);
      pragma Assert (S = Out_Of_Memory);
      Refund (Table, First, Handles, 2, S);
      pragma Assert (S = Success);
      Refund (Table, First, Handles, 1, S);
      pragma Assert (S = Invalid_Argument);

      --  Limits may not strand already charged usage.
      Set_Limit (Table, First,
                         (Pages => 4, Handles => 2, Threads => 0,
                          Weight => 100), S);
      pragma Assert (S = Busy);
      Set_Limit (Table, First,
                         (Pages => 20, Handles => 2, Threads => 0,
                          Weight => 100), S);
      pragma Assert (S = Success);

      --  Destroying a domain that still holds pages is refused.
      Destroy (Table, First, S);
      pragma Assert (S = Busy);
      Refund (Table, First, Pages, 6, S);
      Destroy (Table, First, S);
      pragma Assert (S = Success);
      Destroy (Table, First, S);
      pragma Assert (S = Bad_Handle); -- stale generation

      --  Jobs integration: the manager owns its domain table, so the
      --  domain is created there; page estimates charge at admission and
      --  refund on completion, failure and cancellation.
      Jobs.Initialize (Job);
      Create (Job.Accounts, (Pages => 24, Handles => 0, Threads => 0,
                             Weight => 100), First, S);
      pragma Assert (S = Success);
      Jobs.Submit (Job, "/bin/small", 5, Jobs.Batch, 1000, 5,
                   U64 (First), Id, S);
      pragma Assert (S = Success and Id /= Jobs.No_Job);
      Jobs.Submit (Job, "/bin/large", 9, Jobs.Batch, 1000, 20,
                   U64 (First), Id, S);
      pragma Assert (S = Success);
      Jobs.Submit (Job, "/bin/ghost", 9, Jobs.Batch, 1000, 1,
                   U64 (Second) + 4096, Id, S);
      pragma Assert (S = Bad_Handle); -- unknown domain refused at submit
      Jobs.Admit (Job, Program, Program_Length, Job_Pages, Id, S);
      pragma Assert (S = Success and
                     Program (1 .. Program_Length) = "/bin/large");
      pragma Assert (Holding (Job.Accounts, First, Pages) = 20);
      --  The 5-page job no longer fits the domain bound of 24 once the
      --  20-page job is admitted. A failed Admit zeroes its out parameter,
      --  so keep the large job's handle before the exhaustion probe.
      declare
         Large_Id : constant Jobs.Job_Id := Id;
      begin
         Jobs.Admit (Job, Program, Program_Length, Job_Pages, Id, S);
         pragma Assert (S = Out_Of_Memory);
         Jobs.Bind (Job, Large_Id, Process.PID (42), S);
         pragma Assert (S = Success);
         Jobs.Complete (Job, Large_Id, 42, S);
      end;
      pragma Assert (S = Success);
      pragma Assert (Holding (Job.Accounts, First, Pages) = 0);
      Jobs.Admit (Job, Program, Program_Length, Job_Pages, Id, S);
      pragma Assert (S = Success and
                     Program (1 .. Program_Length) = "/bin/small");
      pragma Assert (Holding (Job.Accounts, First, Pages) = 5);
      Jobs.Fail (Job, Id, S);
      pragma Assert (S = Success);
      pragma Assert (Holding (Job.Accounts, First, Pages) = 0);
      Jobs.Submit (Job, "/bin/cancelled", 1, Jobs.Batch, 1000, 3,
                   U64 (First), Id, S);
      pragma Assert (S = Success);
      Jobs.Admit (Job, Program, Program_Length, Job_Pages, Id, S);
      pragma Assert (S = Success);
      pragma Assert (Holding (Job.Accounts, First, Pages) = 3);
      Jobs.Cancel (Job, Id, S);
      pragma Assert (S = Success);
      pragma Assert (Holding (Job.Accounts, First, Pages) = 0);
      Ada.Text_IO.Put_Line
        ("PASS resource domains: bounds, refunds, jobs admission");
   end Run;
end Test_Domains;
