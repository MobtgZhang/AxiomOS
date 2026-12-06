with AxiomOS.HAL.MMU;
with AxiomOS.HAL.Console;
with AxiomOS.Raw;
with AxiomOS.HAL.CPU;
package body AxiomOS.Memory.Spaces is
   use type U64;
   function Valid (Address, Length : U64) return Boolean is
     (Address >= User_First and then Address < User_End and then
      Length > 0 and then Length <= User_End - Address and then
      Aligned (Address, Page_Size) and then Aligned (Length, Page_Size));
   function Allowed (Rights : Virtual.Permissions) return Boolean is
     (Rights.User and then Rights.Readable and then not Rights.Device and then
      not (Rights.Writable and Rights.Executable));
   function Find (Space : Virtual.Address_Space; Address, Length : U64) return Natural is
      Index : constant Natural := Virtual.Lookup (Space, Address);
   begin
      return (if Index /= 0 and then Space.Entries (Index).Virtual_Base = Address and then
               Space.Entries (Index).Length = Length then Index else 0);
   end Find;

   procedure Install_Frame (Pages : in out Physical.Allocator; Root, Address, Slot : U64;
                            Rights : Virtual.Permissions; Result : out Status) is
      Base : U64;
      S : Status;
   begin
      Physical.Allocate (Pages, 1, Page_Size, Physical.Process, Base, Result);
      if Result /= Success then return; end if;
      Raw.Zero (Base, Page_Size);
      if Rights.Executable then HAL.CPU.Sync_Code (Base, Page_Size); end if;
      HAL.MMU.Map_Page (Pages, Root, Address, Base, Rights, Result);
      if Result /= Success then
         HAL.MMU.Unmap_Page (Pages, Root, Address, S);
         Physical.Release (Pages, Base, 1, S);
      else
         Raw.Store64 (Slot, Base);
      end if;
   end Install_Frame;

   procedure Map_Anonymous (Pages : in out Physical.Allocator;
                            Space : in out Virtual.Address_Space; Root, Address, Length : U64;
                            Rights : Virtual.Permissions; Result : out Status; Deferred : Boolean) is
      Frames, Installed : U64 := 0;
      S : Status;
   begin
      Physical.Allocate (Pages, 1, Page_Size, Physical.User_Metadata, Frames, Result);
      if Result /= Success then return; end if;
      Virtual.Map_Frames (Space, Address, Frames, Length, Rights, Deferred, Result);
      if Result /= Success then Physical.Release (Pages, Frames, 1, S); return; end if;
      if Deferred then Raw.Zero (Frames, Page_Size); return; end if;
      while Installed < Length / Page_Size loop
         Install_Frame (Pages, Root, Address + Installed * Page_Size, Frames + Installed * 8, Rights, Result);
         exit when Result /= Success;
         Installed := Installed + 1;
      end loop;
      if Result /= Success then
         while Installed /= 0 loop
            Installed := Installed - 1;
            HAL.MMU.Unmap_Page (Pages, Root, Address + Installed * Page_Size, S);
            Physical.Release (Pages, Raw.Load64 (Frames + Installed * 8), 1, S);
         end loop;
         Virtual.Unmap (Space, Address, Length, S);
         Physical.Release (Pages, Frames, 1, S);
      end if;
   end Map_Anonymous;

   procedure Allocate (Pages : in out Physical.Allocator;
                       Space : in out Virtual.Address_Space; Root : U64;
                       Address, Length : U64; Rights : Virtual.Permissions;
                       Result : out Status; Deferred : Boolean := False) is
      Committed : U64 := 0;
   begin
      Result := Invalid_Argument;
      if Root = 0 or else Length > Max_Allocation or else not Valid (Address, Length) or else not Allowed (Rights) or else
        (Deferred and then Rights.Executable) then return; end if;
      for M of Space.Entries loop
         if M.Active and then M.Virtual_Base >= User_First and then M.Virtual_Base < User_End then
            Committed := Committed + M.Length;
         end if;
      end loop;
      if Committed > Max_Committed - Length then Result := No_Space; return; end if;
      Map_Anonymous (Pages, Space, Root, Address, Length, Rights, Result, Deferred);
   end Allocate;

   procedure Allocate_Stack (Pages : in out Physical.Allocator;
                             Space : in out Virtual.Address_Space; Root, Base, Length : U64;
                             Result : out Status) is
   begin
      Result := Invalid_Argument;
      if Root /= 0 and then Base < User_First and then Length <= User_First - Base then
         Map_Anonymous (Pages, Space, Root, Base, Length, (True, True, False, True, False), Result, False);
      end if;
   end Allocate_Stack;

   procedure Populate (Pages : in out Physical.Allocator;
                       Space : Virtual.Address_Space; Root, Address, Length : U64;
                       Write : Boolean; Result : out Status) is
      Page : U64 := Address - Address mod Page_Size;
      Index : Natural;
      Slot : U64;
      Installed : array (Positive range 1 .. Natural (Max_Committed / Page_Size)) of U64;
      Count : Natural := 0;
      Rollback : Status;
   begin
      Result := Permission_Denied;
      if Root = 0 or else not Virtual.Check_User (Space, Address, Length, Write) then return; end if;
      Result := Success;
      while Page <= Address + Length - 1 loop
         Index := Virtual.Lookup (Space, Page);
         declare Item : Virtual.Mapping renames Space.Entries (Index);
         begin
            if Item.Deferred then
               Slot := Virtual.Frame_Slot (Item, Page - Item.Virtual_Base);
               if Raw.Load64 (Slot) = 0 then
                  if Count = Installed'Length then Result := Corrupt; exit; end if;
                  Install_Frame (Pages, Root, Page, Slot, Item.Access_Rights, Result);
                  exit when Result /= Success;
                  Count := Count + 1;
                  Installed (Count) := Page;
               end if;
            end if;
         end;
         Page := Page + Page_Size;
      end loop;
      if Result = Success then return; end if;
      for Cursor in reverse 1 .. Count loop
         Page := Installed (Cursor);
         Index := Virtual.Lookup (Space, Page);
         Slot := Virtual.Frame_Slot (Space.Entries (Index), Page - Space.Entries (Index).Virtual_Base);
         HAL.MMU.Unmap_Page (Pages, Root, Page, Rollback);
         if Rollback /= Success then Result := Corrupt; return; end if;
         Physical.Release (Pages, Raw.Load64 (Slot), 1, Rollback);
         if Rollback /= Success then Result := Corrupt; return; end if;
         Raw.Store64 (Slot, 0);
      end loop;
   end Populate;

   procedure Reclaim_Zero_Pages (Pages : in out Physical.Allocator;
                                 Space : Virtual.Address_Space; Root : U64;
                                 Budget : in out Natural; Limit : Positive;
                                 Reclaimed : out Natural; Result : out Status;
                                 Keep_Address : U64 := 0; Keep_Length : U64 := 0) is
      function Is_Zero (Frame : U64) return Boolean is
      begin
         for Word in 0 .. Page_Size / 8 - 1 loop
            if Raw.Load64 (Frame + Word * 8) /= 0 then return False; end if;
         end loop;
         return True;
      end Is_Zero;
   begin
      Reclaimed := 0;
      Result := Invalid_Argument;
      if Root = 0 or else Keep_Length > U64'Last - Keep_Address then return; end if;
      Result := Success;
      for Index in 1 .. Space.Count loop
         exit when Budget = 0 or else Reclaimed = Limit;
         declare Item : Virtual.Mapping renames Space.Entries (Index);
         begin
            if Item.Deferred and then not Item.Access_Rights.Executable then
               for Offset in 0 .. Item.Length / Page_Size - 1 loop
                  declare
                     Page : constant U64 := Item.Virtual_Base + Offset * Page_Size;
                     Slot : constant U64 := Virtual.Frame_Slot (Item, Offset * Page_Size);
                     Frame : constant U64 := Raw.Load64 (Slot);
                  begin
                     if Frame /= 0 and then (Keep_Length = 0 or else
                       Page >= Keep_Address + Keep_Length or else Page + Page_Size <= Keep_Address) then
                        Budget := Budget - 1;
                        if Is_Zero (Frame) then
                           HAL.MMU.Unmap_Page (Pages, Root, Page, Result);
                           if Result /= Success then Result := Corrupt; return; end if;
                           Raw.Store64 (Slot, 0);
                           Physical.Release (Pages, Frame, 1, Result);
                           if Result /= Success then Result := Corrupt; return; end if;
                           Reclaimed := Reclaimed + 1;
                        end if;
                        exit when Budget = 0 or else Reclaimed = Limit;
                     end if;
                  end;
               end loop;
            end if;
         end;
      end loop;
   end Reclaim_Zero_Pages;

   procedure Populate_With_Reclaim (Pages : in out Physical.Allocator;
                                    Space : Virtual.Address_Space; Root, Address, Length : U64;
                                    Write : Boolean; Result : out Status) is
      Budget : Natural := 64;
      Reclaimed : Natural;
      Goal : Positive;
   begin
      Populate (Pages, Space, Root, Address, Length, Write, Result);
      if Result /= Out_Of_Memory then return; end if;
      Goal := Positive (U64'Min (16, (Address mod Page_Size + Length - 1) / Page_Size + 4));
      Reclaim_Zero_Pages (Pages, Space, Root, Budget, Goal, Reclaimed, Result, Address, Length);
      if Result /= Success then return; end if;
      Result := Out_Of_Memory;
      if Reclaimed /= 0 then Populate (Pages, Space, Root, Address, Length, Write, Result); end if;
   end Populate_With_Reclaim;

   procedure Release_Backing (Pages : in out Physical.Allocator;
                              Item : Virtual.Mapping; Result : out Status) is
      Base : U64;
   begin
      if Item.Frame_List = 0 then
         Physical.Release (Pages, Item.Physical_Base, Positive (Item.Length / Page_Size), Result);
         return;
      end if;
      for Index in 0 .. Item.Length / Page_Size - 1 loop
         Base := Virtual.Backing_Address (Item, Index * Page_Size);
         if Base /= 0 then
            Physical.Release (Pages, Base, 1, Result);
            if Result /= Success then return; end if;
         end if;
      end loop;
      Physical.Release (Pages, Item.Frame_List, 1, Result);
   end Release_Backing;
   procedure Release_Mapping (Pages : in out Physical.Allocator;
                              Space : in out Virtual.Address_Space; Root : U64;
                              Address, Length : U64; Result : out Status) is
      Index : constant Natural := Find (Space, Address, Length);
      PA : U64;
      Backing : U64;
      Rights : Virtual.Permissions;
      S : Status;
   begin
      Result := Not_Found;
      if Index = 0 then return; end if;
      -- Validate all leaves before modifying either hardware or ownership.
      for I in 0 .. Natural (Length / Page_Size) - 1 loop
         Backing := Virtual.Backing_Address (Space.Entries (Index), U64 (I) * Page_Size);
         HAL.MMU.Query_Page (Root, Address + U64 (I) * Page_Size, PA, Rights, Result);
         if Backing = 0 and then Space.Entries (Index).Deferred and then Result = Not_Found then
            goto Next_Leaf;
         end if;
         if Result /= Success then return; end if;
         if not Rights.User or else PA /= Backing then
            Result := Corrupt; return;
         end if;
         <<Next_Leaf>>
         null;
      end loop;
      for I in 0 .. Natural (Length / Page_Size) - 1 loop
         if Virtual.Backing_Address (Space.Entries (Index), U64 (I) * Page_Size) /= 0 then
            HAL.MMU.Unmap_Page (Pages, Root, Address + U64 (I) * Page_Size, Result);
            if Result /= Success then return; end if;
         end if;
      end loop;
      Release_Backing (Pages, Space.Entries (Index), Result);
      if Result /= Success then return; end if;
      Virtual.Unmap (Space, Address, Length, S);
      Result := S;
   end Release_Mapping;

   procedure Release_Stack (Pages : in out Physical.Allocator;
                            Space : in out Virtual.Address_Space; Root, Base, Length : U64;
                            Result : out Status) is
   begin
      Result := Invalid_Argument;
      if Root /= 0 and then Base < User_First and then Length <= User_First - Base then
         Release_Mapping (Pages, Space, Root, Base, Length, Result);
      end if;
   end Release_Stack;
   function Slice (Item : Virtual.Mapping; First, Stop : U64) return Virtual.Mapping is
      Part : Virtual.Mapping := Item;
   begin
      Part.Frame_Offset := Item.Frame_Offset + (First - Item.Virtual_Base);
      Part.Virtual_Base := First;
      Part.Length := Stop - First;
      return Part;
   end Slice;

   procedure Change (Pages : in out Physical.Allocator;
                     Space : in out Virtual.Address_Space; Root : U64;
                     Address, Length : U64; Remove : Boolean; Rights : Virtual.Permissions;
                     Result : out Status) is
      Updated : Virtual.Address_Space;
      First_Index, Last_Index, Reserved : Natural := 0;
      Extra : array (Positive range 1 .. 2) of U64;
      Extra_Count : Natural := 0;
      Stop, Cursor, Backing, PA : U64;
      Previous : Virtual.Permissions;
      Part : Virtual.Mapping;
      Cleanup : Status;
      procedure Append (Item : Virtual.Mapping) is
      begin
         if Result /= Success then return; end if;
         if Updated.Count = Virtual.Max_Mappings then Result := No_Space; return; end if;
         Updated.Count := Updated.Count + 1;
         Updated.Entries (Updated.Count) := Item;
      end Append;
   begin
      Result := Invalid_Argument;
      if Root = 0 or else Length > Max_Committed or else not Valid (Address, Length) or else
        (not Remove and then not Allowed (Rights)) then return; end if;
      Stop := Address + Length;
      First_Index := Virtual.Lookup (Space, Address);
      Last_Index := Virtual.Lookup (Space, Stop - 1);
      Result := Not_Found;
      if First_Index = 0 or else Last_Index = 0 then return; end if;
      Cursor := Address;
      for Index in First_Index .. Last_Index loop
         declare Item : Virtual.Mapping renames Space.Entries (Index);
         begin
            if Item.Virtual_Base > Cursor or else Item.Frame_List = 0 or else Item.Virtual_Base < User_First then return; end if;
            if not Remove and then Rights.Executable and then Item.Deferred then Result := Invalid_Argument; return; end if;
            Cursor := U64'Min (Stop, Item.Virtual_Base + Item.Length);
         end;
      end loop;
      Result := Success;
      for Index in 1 .. Space.Count loop
         declare
            Item : Virtual.Mapping renames Space.Entries (Index);
            End_Of_Item : constant U64 := Item.Virtual_Base + Item.Length;
         begin
            if Index not in First_Index .. Last_Index then
               Append (Item);
            else
               if Item.Virtual_Base < Address then
                  Append (Slice (Item, Item.Virtual_Base, Address));
                  Extra_Count := Extra_Count + 1;
                  Extra (Extra_Count) := Item.Frame_List;
               end if;
               if not Remove then
                  Part := Slice (Item, U64'Max (Address, Item.Virtual_Base), U64'Min (Stop, End_Of_Item));
                  Part.Access_Rights := Rights;
                  Append (Part);
               end if;
               if Stop < End_Of_Item then
                  Append (Slice (Item, Stop, End_Of_Item));
                  Extra_Count := Extra_Count + 1;
                  Extra (Extra_Count) := Item.Frame_List;
               end if;
            end if;
            if Result /= Success then return; end if;
         end;
      end loop;
      for Index in First_Index .. Last_Index loop
         Part := Slice (Space.Entries (Index), U64'Max (Address, Space.Entries (Index).Virtual_Base),
                        U64'Min (Stop, Space.Entries (Index).Virtual_Base + Space.Entries (Index).Length));
         for Page in 0 .. Part.Length / Page_Size - 1 loop
            Backing := Virtual.Backing_Address (Part, Page * Page_Size);
            HAL.MMU.Query_Page (Root, Part.Virtual_Base + Page * Page_Size, PA, Previous, Result);
            if not (Backing = 0 and then Part.Deferred and then Result = Not_Found) and then
              (Backing = 0 or else Result /= Success or else not Previous.User or else Backing /= PA) then
               Result := Corrupt;
               return;
            end if;
         end loop;
      end loop;
      for Index in 1 .. Extra_Count loop
         Physical.Retain (Pages, Extra (Index), Result);
         if Result /= Success then
            for Ref in 1 .. Reserved loop Physical.Release (Pages, Extra (Ref), 1, Cleanup); end loop;
            return;
         end if;
         Reserved := Reserved + 1;
      end loop;
      for Index in First_Index .. Last_Index loop
         Part := Slice (Space.Entries (Index), U64'Max (Address, Space.Entries (Index).Virtual_Base),
                        U64'Min (Stop, Space.Entries (Index).Virtual_Base + Space.Entries (Index).Length));
         for Page in 0 .. Part.Length / Page_Size - 1 loop
            Cursor := Part.Virtual_Base + Page * Page_Size;
            Backing := Virtual.Backing_Address (Part, Page * Page_Size);
            if Backing /= 0 then
               if Remove then
                  HAL.MMU.Unmap_Page (Pages, Root, Cursor, Result);
               else
                  if Rights.Executable then HAL.CPU.Sync_Code (Backing, Page_Size); end if;
                  HAL.MMU.Protect_Page (Pages, Root, Cursor, Rights, Result);
               end if;
               if Result /= Success then HAL.Console.Panic ("validated anonymous leaf change"); end if;
            end if;
         end loop;
         if Remove then
            Release_Backing (Pages, Part, Result);
            if Result /= Success then HAL.Console.Panic ("anonymous backing ownership"); end if;
         end if;
      end loop;
      Space := Updated;
      Result := Success;
   end Change;

   procedure Release (Pages : in out Physical.Allocator;
                      Space : in out Virtual.Address_Space; Root : U64;
                      Address, Length : U64; Result : out Status) is
   begin
      Change (Pages, Space, Root, Address, Length, True, (others => <>), Result);
   end Release;

   procedure Protect (Pages : in out Physical.Allocator;
                      Space : in out Virtual.Address_Space; Root : U64;
                      Address, Length : U64; Rights : Virtual.Permissions;
                      Result : out Status) is
   begin
      Change (Pages, Space, Root, Address, Length, False, Rights, Result);
   end Protect;
end AxiomOS.Memory.Spaces;
