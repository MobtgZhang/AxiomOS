with AxiomOS.Memory.Physical;
package AxiomOS.Drivers.Virtio_Block is
   procedure Initialize (PCI_Config : U64;
                         Pages : in out Memory.Physical.Allocator; Result : out Status);
   procedure Read (Offset : U64; Buffer : out Bytes; Result : out Status);
   type Request_Ticket is private;
   Invalid_Ticket : constant Request_Ticket;
   Sector_Size : constant := 512;
   Max_Request_Bytes : constant := 4096;
   Async_Depth : constant := 2;
   subtype Sector is Bytes (0 .. Sector_Size - 1);
   function Can_Park_IO return Boolean;
   function Interrupts_Enabled return Boolean;
   procedure Set_Completion_Owner (CPU, Hardware_Id : U64; Result : out Status);
   procedure Start_Read (LBA : U64; Ticket : out Request_Ticket; Result : out Status;
                         Wake_Scheduler : Boolean := False; Length : Positive := Sector_Size);
   procedure Start_Write (LBA : U64; Buffer : Bytes; Ticket : out Request_Ticket; Result : out Status;
                          Wake_Scheduler : Boolean := False);
   procedure Start_Flush (Ticket : out Request_Ticket; Result : out Status; Wake_Scheduler : Boolean := False);
   function Request_Signalled (Ticket : Request_Ticket) return Boolean;
   function Request_Timed_Out (Ticket : Request_Ticket) return Boolean;
   procedure Collect (Ticket : Request_Ticket; Buffer : out Bytes; Result : out Status);
   procedure Write (Offset : U64; Buffer : Bytes; Result : out Status);
   procedure Flush (Result : out Status);
   function Writable return Boolean;
   -- Lifecycle calls are externally serialized. Read serializes the queue
   -- across CPUs; shutdown frees DMA only after a confirmed device reset.
   procedure Shutdown (Pages : in out Memory.Physical.Allocator; Result : out Status);
   function Capacity return U64;
   function Common_Address return U64;
   function Notify_Address return U64;
   function Config_Address return U64;
   function Interrupt_Table_Address return U64;
   function Interrupt_Status_Address return U64;
   function Interrupt_Completions return U32;
   procedure Enable_Interrupts (Hardware_Id : U64; Result : out Status);
private
   type Request_Ticket is new U64;
   Invalid_Ticket : constant Request_Ticket := 0;
end AxiomOS.Drivers.Virtio_Block;
