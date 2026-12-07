with Interfaces;
with AxiomOS.Raw;
package body AxiomOS.HAL.MMU is
   use type U64;
   procedure Flush_Local with Import, Convention => C,
     External_Name => "axiom_mmu_flush_local";
   procedure Switch_Root (Root : U64)
     with Import, Convention => C, External_Name => "axiom_switch_root";
   function Address_Of (PTE : U64) return U64 is
     (Interfaces.Shift_Right (PTE, 10) * 4096);
   procedure New_Table (Pages : in out Memory.Physical.Allocator;
                         Base : out U64; Result : out Status) is
   begin
      Memory.Physical.Allocate (Pages, 1, 4096, Memory.Physical.Page_Table, Base, Result);
      if Result = Success then Raw.Zero (Base, 4096); end if;
   end New_Table;
   procedure Create (Pages : in out Memory.Physical.Allocator;
                     Info : Boot.Protocol.Boot_Info; Root : out U64;
                     Result : out Status; Identity_Hole : U64 := 0) is
      Directory, L1, P : U64;
   begin
      Root := 0;
      if not Aligned (Identity_Hole, Identity_Block) or else Identity_Hole > Kernel_Identity_Limit - Owner_Identity_Hole then
         Result := Invalid_Argument; return;
      end if;
      if Info.Kernel_Base >= 2 ** 32 then Result := Unsupported; return; end if;
      New_Table (Pages, Root, Result);
      if Result /= Success then
         Destroy (Pages, Root); Root := 0; return;
      end if;
      New_Table (Pages, Directory, Result);
      if Result /= Success then
         Destroy (Pages, Root); Root := 0; return;
      end if;
      Raw.Store64 (Root, (Directory / Page_Size) * 1024 or 1);
      for G in 0 .. 3 loop
         New_Table (Pages, L1, Result);
         if Result /= Success then
            Destroy (Pages, Root); Root := 0; return;
         end if;
         Raw.Store64 (Directory + U64 (G) * 8, (L1 / 4096) * 1024 or 1);
         for I in 0 .. 511 loop
            P := U64 (G) * 2 ** 30 + U64 (I) * 2 ** 21;
            if Identity_Hole = 0 or else P < Identity_Hole or else P >= Identity_Hole + Owner_Identity_Hole then
               Raw.Store64 (L1 + U64 (I) * 8, (P / 4096) * 1024 or 16#C7#);
            end if;
         end loop;
      end loop;
      Result := Success;
   end Create;
   procedure Map_Page (Pages : in out Memory.Physical.Allocator;
                       Root, Virtual_Base, Physical_Base : U64;
                       Rights : Memory.Virtual.Permissions; Result : out Status) is
      Table : U64 := Root;
      Slot, D, Next, Flags, Large_Base : U64;
   begin
      Result := Invalid_Argument;
      if Root = 0 or else not Aligned (Root, Page_Size) or else
        Physical_Base >= 2 ** 48 or else Virtual_Base > Memory.Virtual.Lower_Half_Limit or else
        (Rights.User and then Virtual_Base > Memory.Virtual.User_Limit) or else
        not Aligned (Virtual_Base, 4096) or else not Aligned (Physical_Base, 4096)
        or else not Rights.Readable or else (Rights.Writable and Rights.Executable)
        or else (Rights.Device and Rights.Executable)
      then return; end if;
      for Level in reverse 1 .. 3 loop
         Slot := Table + (Interfaces.Shift_Right (Virtual_Base, 12 + 9 * Level) and 511) * 8;
         D := Raw.Load64 (Slot);
         if (D and 1) = 0 then
            New_Table (Pages, Next, Result);
            if Result /= Success then return; end if;
            Raw.Store64 (Slot, (Next / 4096) * 1024 or 1);
         elsif Level = 1 and then (D and 14) /= 0 then
            New_Table (Pages, Next, Result);
            if Result /= Success then return; end if;
            Large_Base := Address_Of (D);
            Flags := D and 1023;
            for I in 0 .. 511 loop
               Raw.Store64 (Next + U64 (I) * 8,
                 ((Large_Base + U64 (I) * 4096) / 4096) * 1024 or Flags);
            end loop;
            Raw.Store64 (Slot, (Next / 4096) * 1024 or 1);
         else Next := Address_Of (D);
         end if;
         Table := Next;
      end loop;
      Flags := 16#C3#;
      if Rights.Writable then Flags := Flags or 4; end if;
      if Rights.Executable then Flags := Flags or 8; end if;
      if Rights.User then Flags := Flags or 16; end if;
      Raw.Store64 (Table + (Virtual_Base / 4096 mod 512) * 8,
                   (Physical_Base / 4096) * 1024 or Flags);
      Result := Success;
   end Map_Page;
   procedure Query_Page (Root, Virtual_Base : U64; Physical_Base : out U64;
                         Rights : out Memory.Virtual.Permissions; Result : out Status) is
      Table : U64 := Root;
      D, Span : U64;
   begin
      Physical_Base := 0; Rights := (others => False); Result := Invalid_Argument;
      if Root = 0 or else not Aligned (Root, Page_Size) or else
        Virtual_Base > Memory.Virtual.Lower_Half_Limit then return; end if;
      for Level in reverse 0 .. 3 loop
         D := Raw.Load64 (Table + (Interfaces.Shift_Right (Virtual_Base, 12 + Level * 9) and 511) * 8);
         if (D and 1) = 0 then Result := Not_Found; return; end if;
         if (D and 14) /= 0 then
            Span := 2 ** (12 + Level * 9);
            Physical_Base := (Address_Of (D)) / Span * Span + Virtual_Base mod Span;
            Rights.Readable := True; Rights.User := (D and 16) /= 0;
            Rights.Writable := (D and 4) /= 0; Rights.Executable := (D and 8) /= 0;
            Rights.Device := False; Result := Success; return;
         end if;
         Table := Address_Of (D);
      end loop;
      Result := Not_Found;
   end Query_Page;

   procedure Unmap_Page (Pages : in out Memory.Physical.Allocator;
                         Root, Virtual_Base : U64; Result : out Status) is
      type Path is array (Natural range 0 .. 3) of U64;
      Tables, Slots : Path := (others => 0);
      Table : U64 := Root;
      D : U64;
      Lowest : Natural := 3;
      Reclaimed : Natural := 0;
      Empty : Boolean;
      S : Status;
   begin
      Result := Invalid_Argument;
      if Root = 0 or else not Aligned (Root, Page_Size) or else
        not Aligned (Virtual_Base, Page_Size) or else
        Virtual_Base > Memory.Virtual.User_Limit then return; end if;
      Result := Not_Found;
      for Level in reverse 0 .. 3 loop
         Lowest := Level; Tables (Level) := Table;
         Slots (Level) := Table + (Interfaces.Shift_Right (Virtual_Base, 12 + 9 * Level) and 511) * 8;
         D := Raw.Load64 (Slots (Level));
         exit when (D and 1) = 0;
         if (D and 14) /= 0 then
            if Level /= 0 or else not ((D and 16) /= 0) then Result := Permission_Denied; return; end if;
            Raw.Store64 (Slots (Level), 0); Result := Success; exit;
         end if;
         Table := Address_Of (D);
      end loop;
      -- Also prune a partially built path after a failed Map_Page allocation.
      for Level in Lowest .. 2 loop
         Empty := True;
         for I in 0 .. 511 loop
            if Raw.Load64 (Tables (Level) + U64 (I) * 8) /= 0 then Empty := False; exit; end if;
         end loop;
         exit when not Empty;
         Raw.Store64 (Slots (Level + 1), 0);
         Reclaimed := Reclaimed + 1;
      end loop;
      if Result = Success or else Reclaimed /= 0 then Flush_Local; end if;
      for Offset in 1 .. Reclaimed loop
         Memory.Physical.Release (Pages, Tables (Lowest + Offset - 1), 1, S);
      end loop;
   end Unmap_Page;

   procedure Protect_Page (Pages : in out Memory.Physical.Allocator;
                           Root, Virtual_Base : U64;
                           Rights : Memory.Virtual.Permissions; Result : out Status) is
      PA : U64;
      Previous : Memory.Virtual.Permissions;
   begin
      Result := Invalid_Argument;
      if not Aligned (Virtual_Base, Page_Size) or else not Rights.User then return; end if;
      Query_Page (Root, Virtual_Base, PA, Previous, Result);
      if Result /= Success then return; end if;
      if not Previous.User then Result := Permission_Denied; return; end if;
      Map_Page (Pages, Root, Virtual_Base, PA, Rights, Result);
   end Protect_Page;

   procedure Activate (Root : U64) is
   begin Switch_Root (Root); end Activate;
   procedure Destroy (Pages : in out Memory.Physical.Allocator; Root : U64) is
      S : Status;
      procedure Walk (Table : U64; Level : Natural) is
         D : U64;
      begin
         if Level > 0 then
            for I in 0 .. 511 loop
               D := Raw.Load64 (Table + U64 (I) * 8);
               if (D and 15) = 1 then Walk (Address_Of (D), Level - 1); end if;
            end loop;
         end if;
         Memory.Physical.Release (Pages, Table, 1, S);
      end Walk;
   begin
      if Root /= 0 then Walk (Root, 3); end if;
   end Destroy;
end AxiomOS.HAL.MMU;
