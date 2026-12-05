with AxiomOS.Thread_Probe;
with Block_Wait_Probe;
with Sysapi;
with System.Storage_Elements;
package body Preempt_Probe is
   use type Sysapi.Word;
   package Probe renames AxiomOS.Thread_Probe;
   package Addresses renames System.Storage_Elements;
   procedure Seed_Extended (Tag : Sysapi.Word)
     with Import, Convention => C, External_Name => "axiom_probe_fp_seed";
   function Read_Extended return Sysapi.Word
     with Import, Convention => C, External_Name => "axiom_probe_fp_read";
   function Compute return Sysapi.Word is
      Value : Sysapi.Word := 7;
   begin
      for Step in 1 .. 12_000_000 loop
         Value := Value * 1_664_525 + Sysapi.Word (Step);
      end loop;
      return Value;
   end Compute;
   procedure Finish (Code : Sysapi.Word) with No_Return;
   procedure Finish (Code : Sysapi.Word) is
      Ignored : Sysapi.Word;
      pragma Unreferenced (Ignored);
   begin
      Ignored := Sysapi.Call (0, Code, 0, 0);
      loop null; end loop;
   end Finish;
   procedure Main (Argument : Sysapi.Word) is
      Tag : constant Sysapi.Word := 1 + Argument;
      Value : Sysapi.Word;
   begin
      if Read_Extended /= 0 then Finish (82); end if;
      Seed_Extended (Tag);
      Value := Compute;
      if Sysapi.Call (11, 0, 0, 0) = 0 or else Read_Extended /= Tag then Finish (83); end if;
      Finish ((if Value = Probe.Expected then 0 else 99));
   end Main;
   procedure Shared_Main (Argument : Sysapi.Word) is
      Value : aliased Sysapi.Word;
      Stack_Address : constant Sysapi.Word := Sysapi.Word (Addresses.To_Integer (Value'Address));
      Read_Slots : constant Natural := Probe.Slots_First + Probe.Max_Threads;
      Join_Gate : constant Natural := Read_Slots + 2;
      type Results_Array is array (Natural range 0 .. Probe.Edit_Slot) of Sysapi.Word
        with Atomic_Components;
      Results : Results_Array with Import,
        Address => Addresses.To_Address (Addresses.Integer_Address (Probe.Results_Page));
      Cell : Sysapi.Word with Import, Atomic,
        Address => Addresses.To_Address (Addresses.Integer_Address (Probe.Test_Mapping));
      Address : constant Sysapi.Word := Probe.Test_Mapping;
      Check : constant Sysapi.Word := 16#1BAD_CAFE#;
      Entry_Point : constant Sysapi.Word := Sysapi.Word (Addresses.To_Integer (Shared_Main'Address));
   begin
      if Stack_Address not in Probe.Stack_Region .. Probe.Stack_Region + Probe.Max_Threads * Probe.Stack_Stride - 1
        or else Results (0) not in 2 .. Probe.Max_Threads then Finish (99); end if;
      declare
         Index : constant Natural := Natural ((Stack_Address - Probe.Stack_Region) / Probe.Stack_Stride);
         Last : constant Natural := Probe.Slots_First + Natural (Results (0)) - 1;
      begin
         if Argument /= Sysapi.Word (Index) then Finish (89); end if;
         if Read_Extended /= 0 then Finish (82); end if;
         Seed_Extended (Argument + 1);
         if Index = 0 then
            if Sysapi.Call (19, Stack_Address, 0, 0) /= 0 - 6 or else
              Sysapi.Call (20, 1, 0, 0) /= 0 - 2 or else
              Sysapi.Call (20, 2, 0, 0) /= 0 - 4 then Finish (88); end if;
            for Child in 1 .. Natural (Results (0)) - 1 loop
               if Sysapi.Call (19, Entry_Point, Sysapi.Word (Child), 0) /= Sysapi.Word (Child + 1) then
                  Finish (87);
               end if;
            end loop;
            if Sysapi.Call (19, Entry_Point, 0, 0) /= 0 - 9 then Finish (86); end if;
            if Sysapi.Call (12, 0, 0, 0) /= 0 or else Read_Extended /= Argument + 1 then Finish (79); end if;
            if Sysapi.Call (7, Address, 4096, 3) /= Address then Finish (97); end if;
            Cell := Check;
            Results (1) := 1;
         else
            while Results (1) = 0 loop null; end loop;
         end if;
         if Cell /= Check then Finish (96); end if;
         Results (Probe.Slots_First + Index) := 1;
         if Index = 0 then
            if Last >= Probe.Slots_First + 2 then
               while Results (Probe.Slots_First + 2) = 0 loop null; end loop;
               if Sysapi.Call (13, Address, 4096, 1) /= 0 then Finish (95); end if;
            end if;
            for Slot in Probe.Slots_First .. Last loop
               while Results (Slot) = 0 loop null; end loop;
            end loop;
            if Sysapi.Call (13, Address, 4096, 1) /= 0 or else
              Sysapi.Call (8, Address, 4096, 0) /= 0 or else
              Sysapi.Call (7, Address, 4096, 11) /= Address then Finish (95); end if;
            if Sysapi.Call (17, 1, 0, 0) /= 0 or else
              Sysapi.Call (17, 1, 0, 0) /= 0 - 2 then Finish (93); end if;
            Results (1) := 2;
         else
            while Results (1) /= 2 loop null; end loop;
         end if;
         if Cell /= 0 then Finish (94); end if;
         Results (Probe.Slots_First + Index) := 2;
         if Index = 0 then
            for Slot in Probe.Slots_First .. Last loop
               while Results (Slot) < 2 loop null; end loop;
            end loop;
            Value := Compute;
            if Sysapi.Call (18, 1, 0, 0) /= 0 then Finish (92); end if;
         else
            if Sysapi.Call (18, 1, 0, 0) /= 0 - 6 or else
              Sysapi.Call (17, 1, 0, 0) /= 0 then Finish (91); end if;
            Cell := Cell + 1;
            if Sysapi.Call (18, 1, 0, 0) /= 0 then Finish (90); end if;
            Value := Compute;
         end if;
         if Value /= Probe.Expected then Finish (99); end if;
         if Results (0) > 2 and then Index in 0 | 2 then
            declare
               File : constant Sysapi.Word := Block_Wait_Probe.Open_File;
               Lane : constant Natural := Index / 2;
            begin
               Results (Read_Slots + Lane) := 1;
               while Results (Read_Slots + 1 - Lane) = 0 loop null; end loop;
               declare
                  Error : constant Sysapi.Word := Block_Wait_Probe.Check_Read (File);
               begin
                  if Error /= 0 then Finish (70 + Error); end if;
               end;
            end;
         end if;
         if Index = 2 and then Results (Probe.Edit_Slot) /= 0 then
            declare
               Path : aliased constant String := "/etc/.remote-edit-probe";
               Pointer : constant Sysapi.Word := Sysapi.Word (Addresses.To_Integer (Path'Address));
               Created : constant Sysapi.Word := Sysapi.Call (21, Pointer, Path'Length, 0);
            begin
               if Created /= 0 - 11 and then (Created /= 0 or else
                 Sysapi.Call (22, Pointer, Path'Length, 8193) /= 0 or else
                 Sysapi.Call (23, Pointer, Path'Length, 0) /= 0) then Finish (68); end if;
            end;
         end if;
         if Index = 0 then
            if Sysapi.Call (24, Results (0), 0, 0) /= 0 - 2 then Finish (81); end if;
            for CPU in 0 .. Natural (Results (0)) / 2 - 1 loop
               if Sysapi.Call (24, Sysapi.Word (CPU), 0, 0) /= Sysapi.Word (CPU) or else
                 Read_Extended /= Argument + 1 then Finish (80); end if;
            end loop;
         end if;
         if Read_Extended /= Argument + 1 then Finish (83); end if;
         Results (Probe.Slots_First + Index) := Value + Sysapi.Word (Index);
         if Index = 0 then
            Results (Join_Gate) := Sysapi.Call (11, 0, 0, 0);
            for Child in 2 .. Natural (Results (0)) loop
               if Sysapi.Call (20, Sysapi.Word (Child), 0, 0) /= Sysapi.Word (Child + 40) then
                  Finish (85);
               end if;
            end loop;
            if Sysapi.Call (20, 2, 0, 0) /= 0 - 4 then Finish (84); end if;
         else
            if Index = 1 then
               while Results (Join_Gate) = 0 loop null; end loop;
               while Sysapi.Call (11, 0, 0, 0) - Results (Join_Gate) < 100_000 loop null; end loop;
            end if;
            Finish (Sysapi.Word (Index) + 41);
         end if;
      end;
      Finish (0);
   end Shared_Main;
end Preempt_Probe;
