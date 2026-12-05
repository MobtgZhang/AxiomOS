with AxiomOS.Raw;
package body AxiomOS.Memory.Virtual is
   use type U64;
   function Valid_Range (Base, Length : U64; User : Boolean) return Boolean is
     (Base /= 0 and then Fits (Base, Length) and then
      (not User or else (Base <= User_Limit and then
                          Length - 1 <= User_Limit - Base)));

   function Lower_Bound (Space : Address_Space; Address : U64) return Positive is
      Left : Positive := 1;
      Right : Positive := Space.Count + 1;
      Middle : Positive;
   begin
      while Left < Right loop
         Middle := Left + (Right - Left) / 2;
         if Space.Entries (Middle).Virtual_Base < Address then Left := Middle + 1;
         else Right := Middle; end if;
      end loop;
      return Left;
   end Lower_Bound;

   procedure Insert (Space : in out Address_Space; Virtual_Base, Physical_Base, Frame_List,
                     Length : U64; Rights : Permissions; Deferred : Boolean; Result : out Status) is
      Slot : constant Positive := Lower_Bound (Space, Virtual_Base);
   begin
      Result := Invalid_Argument;
      if not Valid_Range (Virtual_Base, Length, Rights.User) or else
        not Aligned (Virtual_Base, Page_Size) or else
        not Aligned (Length, Page_Size) or else not Rights.Readable or else
        (Rights.Writable and Rights.Executable) or else
        (Rights.Device and Rights.Executable)
      then
         return;
      end if;
      if (Slot > 1 and then Virtual_Base - Space.Entries (Slot - 1).Virtual_Base < Space.Entries (Slot - 1).Length) or else
        (Slot <= Space.Count and then Space.Entries (Slot).Virtual_Base - Virtual_Base < Length)
      then
         Result := Already_Exists;
         return;
      end if;
      if Space.Count = Max_Mappings then Result := No_Space; return; end if;
      for Index in reverse Slot .. Space.Count loop Space.Entries (Index + 1) := Space.Entries (Index); end loop;
      Space.Entries (Slot) :=
        (Virtual_Base, Physical_Base, Length, Rights, True, Frame_List, Deferred, 0);
      Space.Count := Space.Count + 1;
      Result := Success;
   end Insert;

   procedure Map (Space : in out Address_Space; Virtual_Base, Physical_Base,
                  Length : U64; Rights : Permissions; Result : out Status) is
   begin
      Result := Invalid_Argument;
      if not Fits (Physical_Base, Length) or else not Aligned (Physical_Base, Page_Size) then return; end if;
      Insert (Space, Virtual_Base, Physical_Base, 0, Length, Rights, False, Result);
   end Map;

   procedure Map_Frames (Space : in out Address_Space; Virtual_Base, Frame_List,
                         Length : U64; Rights : Permissions; Deferred : Boolean; Result : out Status) is
   begin
      Result := Invalid_Argument;
      if Frame_List = 0 or else not Aligned (Frame_List, Page_Size) or else
        Length > Frame_List_Capacity then return; end if;
      Insert (Space, Virtual_Base, 0, Frame_List, Length, Rights, Deferred, Result);
   end Map_Frames;

   function Frame_Slot (Item : Mapping; Offset : U64) return U64 is
     (Item.Frame_List + ((Item.Frame_Offset + Offset) / Page_Size) * 8);

   function Backing_Address (Item : Mapping; Offset : U64) return U64 is
      Base : U64;
   begin
      if Item.Frame_List = 0 then return Item.Physical_Base + Offset; end if;
      Base := Raw.Load64 (Frame_Slot (Item, Offset));
      return (if Base = 0 then 0 else Base + Offset mod Page_Size);
   end Backing_Address;

   procedure Unmap (Space : in out Address_Space; Virtual_Base, Length : U64;
                    Result : out Status) is
      Index : constant Natural := Lookup (Space, Virtual_Base);
   begin
      Result := Not_Found;
      if Index = 0 or else Space.Entries (Index).Virtual_Base /= Virtual_Base or else
        Space.Entries (Index).Length /= Length then return; end if;
      for Cursor in Index .. Space.Count - 1 loop
         Space.Entries (Cursor) := Space.Entries (Cursor + 1);
      end loop;
      Space.Entries (Space.Count) := (others => <>);
      Space.Count := Space.Count - 1;
      Result := Success;
   end Unmap;

   function Lookup (Space : Address_Space; Address : U64) return Natural is
      Index : constant Positive := Lower_Bound (Space, Address);
   begin
      if Index <= Space.Count and then Space.Entries (Index).Virtual_Base = Address then return Index; end if;
      if Index > 1 and then Address - Space.Entries (Index - 1).Virtual_Base < Space.Entries (Index - 1).Length then
         return Index - 1;
      end if;
      return 0;
   end Lookup;

   function Check_User (Space : Address_Space; Address, Length : U64;
                        Write : Boolean := False; Resident : Boolean := False) return Boolean is
      Cursor, Remaining, Step, Offset : U64;
      Index : Natural;
   begin
      if not Valid_Range (Address, Length, True) then return False; end if;
      Cursor := Address;
      Remaining := Length;
      while Remaining > 0 loop
         Index := Lookup (Space, Cursor);
         if Index = 0 then return False; end if;
         declare Item : Mapping renames Space.Entries (Index);
         begin
            if not Item.Access_Rights.User or else not Item.Access_Rights.Readable or else
              (Write and then not Item.Access_Rights.Writable) then return False; end if;
            Offset := Cursor - Item.Virtual_Base;
            Step := U64'Min (Remaining, Item.Length - Offset);
            if Resident and then Item.Deferred then
               if Backing_Address (Item, Offset) = 0 then return False; end if;
               Step := U64'Min (Step, Page_Size - Offset mod Page_Size);
            end if;
         end;
         Remaining := Remaining - Step;
         if Remaining > 0 then Cursor := Cursor + Step; end if;
      end loop;
      return True;
   end Check_User;
end AxiomOS.Memory.Virtual;
