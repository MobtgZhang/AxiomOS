package body AxiomOS.Security.User_Memory is
   use type U64;
   procedure Translate (Space : Memory.Virtual.Address_Space; Address, Length : U64;
                         Write : Boolean; Physical : out U64; Result : out Status) is
   begin
      Physical := 0;
      Result := Permission_Denied;
      if not Memory.Virtual.Check_User (Space, Address, Length, Write, Resident => True) then return; end if;
      declare
         Mapping : Memory.Virtual.Mapping renames Space.Entries (Memory.Virtual.Lookup (Space, Address));
         Offset : constant U64 := Address - Mapping.Virtual_Base;
      begin
         if Length <= Mapping.Length - Offset and then
           (Mapping.Frame_List = 0 or else Length <= Page_Size - Offset mod Page_Size) then
            Physical := Memory.Virtual.Backing_Address (Mapping, Offset);
            Result := Success;
            return;
         end if;
      end;
      Result := Invalid_Argument;
   end Translate;
end AxiomOS.Security.User_Memory;
