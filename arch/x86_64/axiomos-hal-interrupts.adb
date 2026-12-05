with AxiomOS.Raw;
package body AxiomOS.HAL.Interrupts is
   use type U32, U64;
   APIC : constant U64 := 16#FEE0_0000#;
   Destination : U32;
   function APIC_Id return U32
     with Import, Convention => C, External_Name => "axiom_apic_id";
   procedure Initialize_Shootdown (CPU, Hardware_Id : U64; Result : out Status) is
      pragma Unreferenced (CPU);
   begin
      Result := (if Hardware_Id = U64 (APIC_Id) and then Hardware_Id < 256 then Success else Unsupported);
   end Initialize_Shootdown;
   function Send_Shootdown (CPU, Hardware_Id : U64) return Boolean is
      pragma Unreferenced (CPU);
   begin
      if Hardware_Id >= 256 or else (Raw.Load32 (APIC + 16#300#) and 16#1000#) /= 0 then return False; end if;
      Raw.Store32 (APIC + 16#310#, U32 (Hardware_Id) * 2 ** 24);
      Raw.Store32 (APIC + 16#300#, 16#42#);
      return True;
   end Send_Shootdown;
   function Block_Supported return Boolean is (True);
   function Block_Uses_Line return Boolean is (False);
   procedure Block_Connect_Line (Config, Hardware_Id : U64; Result : out Status) is
      pragma Unreferenced (Config, Hardware_Id);
   begin
      Result := Unsupported;
   end Block_Connect_Line;
   function Block_Controller_Address return U64 is (APIC);
   function Block_Is_Destination return Boolean is (APIC_Id = Destination);
   procedure Block_Message (Address : out U64; Data : out U32) is
   begin
      Destination := APIC_Id;
      Address := APIC or U64 (Destination) * 4096;
      Data := 16#41#;
   end Block_Message;
   procedure Block_Acknowledge is
   begin
      Raw.Store32 (APIC + 16#B0#, 0);
   end Block_Acknowledge;
   procedure Block_Wait_Window_Assembly
     with Import, Convention => C, External_Name => "axiom_block_wait_window";
   procedure Block_Wait_Window is
   begin
      Block_Wait_Window_Assembly;
   end Block_Wait_Window;
end AxiomOS.HAL.Interrupts;
