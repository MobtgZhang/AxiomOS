with AxiomOS.Types; use AxiomOS.Types;
package AxiomOS.Memory.Virtual with Preelaborate is
   use type U64;
   Lower_Half_Limit : constant U64 := 16#0000_7FFF_FFFF_FFFF#;
   Owner_Window : constant U64 := 255 * 2 ** 39;
   User_Limit : constant U64 := Owner_Window - 1;
   type Permissions is record
      Readable : Boolean := True;
      Writable, Executable, User, Device : Boolean := False;
   end record;
   type Mapping is record
      Virtual_Base, Physical_Base, Length : U64 := 0;
      Access_Rights : Permissions;
      Active : Boolean := False;
      Frame_List : U64 := 0;
      Deferred : Boolean := False;
      Frame_Offset : U64 := 0;
   end record;
   Max_Mappings : constant := 128;
   Frame_List_Capacity : constant U64 := (Page_Size / 8) * Page_Size;
   type Mapping_Array is array (Positive range 1 .. Max_Mappings) of Mapping;
   type Address_Space is record
      Entries : Mapping_Array;
      Count : Natural range 0 .. Max_Mappings := 0;
   end record;
   procedure Map (Space : in out Address_Space; Virtual_Base, Physical_Base,
                  Length : U64; Rights : Permissions; Result : out Status);
   procedure Map_Frames (Space : in out Address_Space; Virtual_Base, Frame_List,
                         Length : U64; Rights : Permissions; Deferred : Boolean; Result : out Status);
   function Frame_Slot (Item : Mapping; Offset : U64) return U64;
   function Backing_Address (Item : Mapping; Offset : U64) return U64;
   procedure Unmap (Space : in out Address_Space; Virtual_Base, Length : U64;
                    Result : out Status);
   function Check_User (Space : Address_Space; Address, Length : U64;
                        Write : Boolean := False; Resident : Boolean := False) return Boolean;
   function Lookup (Space : Address_Space; Address : U64) return Natural;
   function Valid_Range (Base, Length : U64; User : Boolean) return Boolean;
end AxiomOS.Memory.Virtual;
